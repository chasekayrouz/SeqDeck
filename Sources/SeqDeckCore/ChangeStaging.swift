import Foundation

/// The user's decisions in a change review. Nothing is preselected: an empty selection stages nothing.
public struct ChangeSelection: Sendable, Equatable {
    /// Proposals to accept. A proposal in a conflict is staged only through that conflict's choice.
    public var accepted: Set<Int>
    /// Explicitly chosen alternatives per conflict ID: usually one, or several mutually compatible ones.
    public var choices: [Int: Set<Int>]
    public init(accepted: Set<Int> = [], choices: [Int: Set<Int>] = [:]) { self.accepted = accepted; self.choices = choices }
    /// Chooses one alternative of a conflict, replacing any earlier choice there.
    public mutating func choose(_ proposal: Int, in conflict: Int) { choices[conflict] = [proposal] }
}

public enum ChangeStagingError: Error, Equatable, LocalizedError {
    case nothingSelected
    case unknownProposal(Int)
    case unknownConflict(Int)
    case ineligible(proposal: Int, reasons: [ChangeProposal.Ineligibility])
    /// An accepted proposal is in a conflict whose choice does not include it.
    case unresolvedConflict(Int)
    case notAnAlternative(conflict: Int, proposal: Int)
    /// Two staged proposals are alternatives no read shows together.
    case incompatible(Int, Int)
    case overlapping(Range<Int>, Range<Int>)
    case invalidEdit(String)
    /// The bases are not the reference snapshot the changes were staged against.
    case referenceMismatch
    /// An indel's placement is not the one chosen for this record's features: the changes were staged
    /// without the record, or against different features.
    case placementMismatch

    public var errorDescription: String? {
        func place(_ range: Range<Int>) -> String {
            range.isEmpty ? "bond \(range.lowerBound.formatted())" : range.count == 1 ? "\((range.lowerBound + 1).formatted())"
                : "\((range.lowerBound + 1).formatted())–\(range.upperBound.formatted())"
        }
        switch self {
        case .nothingSelected: return "No changes are selected."
        case .unknownProposal: return "A selected change is no longer in this review; review the comparison again."
        case .unknownConflict: return "A chosen alternative is no longer in this review; review the comparison again."
        case let .ineligible(_, reasons): return "A selected change cannot be accepted. " + reasons.map(\.explanation).joined(separator: " ")
        case .unresolvedConflict: return "Choose among the alternative changes before accepting one."
        case .notAnAlternative: return "The chosen change is not one of that conflict's alternatives."
        case .incompatible: return "Two chosen changes are alternatives that no read shows together; accept one."
        case let .overlapping(a, b): return "Changes at \(place(a)) and \(place(b)) overlap; accept at most one."
        case let .invalidEdit(message): return message
        case .referenceMismatch: return "The reference changed after these changes were staged; review the comparison again."
        case .placementMismatch: return "These changes were staged for different features; stage them again against the record’s current version."
        }
    }
}

/// One staged proposal.
public struct StagedChange: Identifiable, Sendable, Equatable {
    /// The proposal's ID in its review.
    public let id: Int
    /// Index of its `replace` primitive in `StagedChangeSet.script`, as in `InsertionChoice.step` and
    /// `FeatureExtension.step` (an inserted change may offer per-feature Extend choices).
    public let step: Int
    public let kind: ChangeProposal.Kind
    /// Applied reference (predecessor) coordinates; empty at an insertion's bond. For an indel this is
    /// the placement chosen in `window` (see `ChangeReview.stage(_:against:)`).
    public let range: Range<Int>
    public let referenceBases: String
    public let replacement: String
    /// The proposal's canonical, left-normalized placement and bases, which the review grouped reads by.
    public let canonicalRange: Range<Int>
    public let canonicalReplacement: String
    /// Reference bases spanned by every equivalent placement (`ChangeProposal.window`).
    public let window: Range<Int>
    /// The applied change in one-based terms, with the proposal's evidence.
    public let summary: String
    /// The indel is applied at an equivalent placement other than its canonical one, off a feature boundary.
    public var isRepositioned: Bool { range != canonicalRange }
}

/// Validated changes for one `accept_changes` version.
///
/// `script` is the DNA engine's edit script: one `Replace` per change, ordered right to left (descending
/// start, then descending end), so every primitive's reference coordinates are still valid when it runs
/// and no offset is adjusted. Edits may touch but never overlap; an insertion at a replaced range's edge
/// stays outside it. No edit crosses a circular origin, so the script never rotates and the origin never
/// moves. Plan it with `plan(record:options:)` (features, CDS consequences, blocked features), commit it
/// with `Repository.commitAcceptedChanges(_:recordID:expectedCurrentVersionID:options:)`, then rerun
/// the comparison against the new version.
public struct StagedChangeSet: Sendable, Equatable {
    /// Ordered by position.
    public let changes: [StagedChange]
    public let script: EditScript
    /// The evidence the commit stores. `reference.versionID` is nil until the repository binds it.
    public let provenance: AcceptedChangesProvenance

    public var lengthBefore: Int { provenance.reference.length }
    public var lengthAfter: Int { changes.reduce(lengthBefore) { $0 + $1.replacement.utf8.count - $1.range.count } }
    /// The commit's undo action name: "Accept Change" or, for example, "Accept 3 Changes".
    public var actionName: String { changes.count == 1 ? "Accept Change" : "Accept \(changes.count.formatted()) Changes" }

    /// The feature transform of these changes on the record version they were staged against. Refuses
    /// other DNA or topology, and features for which the indels would be placed differently.
    /// Blocked features must be removed (`EditOptions.removedFeatureIDs`) before commit.
    public func plan(record: RecordVersionContent, options: EditOptions = EditOptions()) throws -> EditPlan {
        try check(target: record)
        return try FeatureTransform.plan(record: record, edits: script, options: options)
    }

    /// `record` is the staged reference snapshot, and every indel sits where `ChangePlacement` puts it
    /// for the record's features. The repository runs this inside the commit transaction.
    func check(target record: RecordVersionContent) throws {
        try verify(bases: record.bases, topology: record.topology)
        let canonical = changes.map { ChangePlacement.Edit(range: $0.canonicalRange, bases: $0.canonicalReplacement) }
        let placed = ChangePlacement.place(canonical, reference: Array(record.bases.utf8), circular: record.topology == .circular,
                                           features: record.features)
        guard placed == changes.map({ ChangePlacement.Edit(range: $0.range, bases: $0.replacement) }) else {
            throw ChangeStagingError.placementMismatch
        }
    }

    /// The new reference bases. Refuses any reference other than the staged snapshot.
    public func apply(to reference: ComparisonInput) throws -> String {
        guard reference.id == provenance.reference.id else { throw ChangeStagingError.referenceMismatch }
        try verify(bases: reference.bases, topology: reference.topology)
        return try script.apply(to: reference.bases, topology: reference.topology)
    }

    /// The reference with the changes applied, keeping its identity, name, topology and source, for
    /// rerunning the comparison when the new version's content is not at hand.
    public func updatedReference(_ reference: ComparisonInput) throws -> ComparisonInput {
        ComparisonInput(id: reference.id, name: reference.name, bases: try apply(to: reference), topology: reference.topology, source: reference.source)
    }

    private func verify(bases: String, topology: Topology) throws {
        guard bases.utf8.count == provenance.reference.length, topology == provenance.reference.topology,
              ComparisonInput.checksum(Data(bases.utf8)) == provenance.reference.sha256 else { throw ChangeStagingError.referenceMismatch }
    }
}

extension ChangeReview {
    /// Validates a selection: every proposal exists and is eligible, every proposal in a conflict was
    /// explicitly chosen, no two staged proposals are incompatible, and no edits overlap.
    ///
    /// Stage against the record version the comparison used (`target`, whose DNA and topology must be
    /// the reference snapshot) to plan and commit the changes. All placements in an indel's window give
    /// identical DNA; the canonical (leftmost) one is kept unless it lands on a feature boundary, and
    /// then the leftmost placement that lands on none is used (`ChangePlacement`). Without a target
    /// every indel keeps its canonical placement, which suits analysis of the DNA alone.
    public func stage(_ selection: ChangeSelection, against target: RecordVersionContent? = nil) throws -> StagedChangeSet {
        var staged = Set<Int>()
        for id in selection.accepted.sorted() {
            guard proposals.indices.contains(id) else { throw ChangeStagingError.unknownProposal(id) }
            let proposal = proposals[id]
            guard proposal.isEligible else { throw ChangeStagingError.ineligible(proposal: id, reasons: proposal.ineligibility) }
            if let conflict = proposal.conflict, selection.choices[conflict]?.contains(id) != true { throw ChangeStagingError.unresolvedConflict(conflict) }
            staged.insert(id)
        }
        for (conflict, ids) in selection.choices.sorted(by: { $0.key < $1.key }) {
            guard conflicts.indices.contains(conflict) else { throw ChangeStagingError.unknownConflict(conflict) }
            for id in ids.sorted() {
                guard conflicts[conflict].alternatives.contains(id) else { throw ChangeStagingError.notAnAlternative(conflict: conflict, proposal: id) }
                staged.insert(id)
            }
        }
        guard !staged.isEmpty else { throw ChangeStagingError.nothingSelected }
        let chosen = staged.sorted().map { proposals[$0] } // IDs are in position order
        for proposal in chosen {
            if let other = proposal.incompatible.first(where: staged.contains) { throw ChangeStagingError.incompatible(min(proposal.id, other), max(proposal.id, other)) }
        }
        let r = Array(reference.bases.utf8), n = r.count
        let canonical = chosen.map { ChangePlacement.Edit(range: $0.range, bases: $0.replacement) }
        var (script, steps) = try Self.script(chosen.indices.map { (chosen[$0].id, canonical[$0].range, canonical[$0].bases) },
                                              length: n, topology: reference.topology)
        var placed = canonical
        if let target {
            guard target.bases == reference.bases, target.topology == reference.topology else { throw ChangeStagingError.referenceMismatch }
            placed = ChangePlacement.place(canonical, reference: r, circular: reference.topology == .circular, features: target.features)
            // A placement never crosses another staged change, so the order, and every step, is unchanged.
            if placed != canonical {
                (script, steps) = try Self.script(chosen.indices.map { (chosen[$0].id, placed[$0].range, placed[$0].bases) },
                                                  length: n, topology: reference.topology)
            }
        }
        let changes = chosen.indices.map { index -> StagedChange in
            let proposal = chosen[index], edit = placed[index]
            let referenceBases = String(decoding: r[edit.range], as: UTF8.self)
            let title = ChangeText.change(kind: proposal.kind, range: edit.range, referenceBases: referenceBases, replacement: edit.bases, length: n)
            return StagedChange(id: proposal.id, step: steps[proposal.id]!, kind: proposal.kind, range: edit.range, referenceBases: referenceBases,
                                replacement: edit.bases, canonicalRange: proposal.range, canonicalReplacement: proposal.replacement,
                                window: proposal.window, summary: "\(title) · \(proposal.evidence)")
        }
        let queries = Dictionary(uniqueKeysWithValues: comparisons.map { ($0.query.id, $0) })
        let records = zip(chosen, changes).map { proposal, change in
            AcceptedChangeRecord(step: change.step, start: change.range.lowerBound, end: change.range.upperBound,
                referenceBases: change.referenceBases, replacement: change.replacement, kind: proposal.kind,
                canonicalStart: proposal.range.lowerBound, canonicalReplacement: proposal.replacement,
                windowStart: proposal.window.lowerBound, windowEnd: proposal.window.upperBound,
                canonicalized: proposal.canonicalized, support: proposal.support.count, coverage: proposal.coverage,
                contradiction: proposal.opposition.count, differing: proposal.differing.count, ambiguous: proposal.ambiguous.count,
                reads: proposal.support.map { ReadProvenance($0, comparison: queries[$0.read.id]!) })
        }
        let provenance = AcceptedChangesProvenance(
            reference: .init(id: reference.id, versionID: nil, name: reference.name, sha256: reference.sha256, length: n, topology: reference.topology),
            method: .current, changes: records,
            excludedReads: excludedReads.map { .init(queryID: $0.id, name: $0.name, reason: $0.exclusion!) })
        return StagedChangeSet(changes: changes, script: script, provenance: provenance)
    }

    /// Half-step footprint of an edit (base `i` at `2i + 1`, bond `j` at `2j`): touching edits do not overlap.
    static func footprint(_ range: Range<Int>) -> ClosedRange<Int> {
        range.isEmpty ? (2 * range.lowerBound)...(2 * range.lowerBound) : (2 * range.lowerBound + 1)...(2 * range.upperBound - 1)
    }

    /// Right-to-left `Replace` primitives for non-overlapping edits in reference coordinates, with the step of
    /// each edit's ID. Touching edits are allowed; a shared insertion bond or an edit inside another is not.
    static func script(_ edits: [(id: Int, range: Range<Int>, bases: String)], length n: Int, topology: Topology) throws -> (EditScript, [Int: Int]) {
        for edit in edits {
            guard edit.range.lowerBound >= 0, edit.range.upperBound <= n else {
                throw ChangeStagingError.invalidEdit("A change at \(edit.range) is outside the \(n) bp reference.")
            }
            guard edit.bases.utf8.allSatisfy(DNAAlphabet.isDefinite) else {
                throw ChangeStagingError.invalidEdit("Accepted bases must be A, C, G or T; “\(edit.bases)” is not.")
            }
        }
        let ascending = edits.sorted { (footprint($0.range).lowerBound, $0.id) < (footprint($1.range).lowerBound, $1.id) }
        var reach: (end: Int, range: Range<Int>)?
        for edit in ascending {
            let print = footprint(edit.range)
            if let reach, print.lowerBound <= reach.end { throw ChangeStagingError.overlapping(reach.range, edit.range) }
            if print.upperBound > reach?.end ?? Int.min { reach = (print.upperBound, edit.range) }
        }
        let order = edits.sorted { ($0.range.lowerBound, $0.range.upperBound) > ($1.range.lowerBound, $1.range.upperBound) }
        let script = EditScript(order.map { .replace(start: $0.range.lowerBound, end: $0.range.upperBound, bases: $0.bases) })
        do { _ = try script.lengths(from: n, topology: topology) } catch { throw ChangeStagingError.invalidEdit(error.localizedDescription) }
        return (script, Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1.id, $0) }))
    }
}

// MARK: - Placement

/// Where staged indels are applied on a record (ADR 0002, accept-change placement clarification).
///
/// Every placement in an indel's window yields identical DNA, and aggregation groups reads by the
/// leftmost (canonical) one. That bond can coincide with a feature boundary that the change does not
/// biologically touch: deleting one A from a feature spanning exactly AAAA at its first base would
/// trim the feature's 5′ end and mark it partial. So, per indel in position order:
/// - The candidates are its equivalent placements reachable from the canonical one, one base at a time,
///   without the swept span meeting another staged change. Staged changes are fixed, and those to the
///   left at their own chosen placements, so the combined DNA is unchanged and so is the script order.
/// - A placement *lands on a boundary* of a feature when the ADR 0002 rules applied to that feature's
///   location alone would remove it, trim it, remove one of its parts or change a site's flank, or, for
///   an insertion, put the bases at an edge where only an explicit Extend choice could include them.
/// - The canonical placement is kept unless it lands on a boundary; then the leftmost candidate that
///   lands on none is used. When every candidate lands on one, the canonical placement is kept.
/// Substitutions and replacements have exactly one placement. Pure and deterministic.
enum ChangePlacement {
    struct Edit: Equatable, Sendable {
        let range: Range<Int>
        let bases: String
    }

    /// `edits` are non-overlapping and in position order, in reference coordinates.
    static func place(_ edits: [Edit], reference r: [UInt8], circular: Bool, features: [SequenceFeature]) -> [Edit] {
        let n = r.count, molecule = MoleculeShape(length: n, circular: circular)
        guard !features.isEmpty, edits.contains(where: { $0.range.isEmpty || $0.bases.isEmpty }) else { return edits }
        // A feature can prefer one placement only through a segment end or site within the indel's reach.
        let located = features.map { feature -> (location: FeatureLocation, bonds: [Int]) in
            var leaves = [LocationTransform.Leaf]()
            _ = LocationTransform.walk(feature.location, into: &leaves)
            return (feature.location, leaves.flatMap { leaf -> [Int] in
                switch leaf.location {
                case let .span(s, e, _, _): return [s, e]
                case .between(_, let right): return LocationTransform.isOriginSite(leaf.location, length: n) ? [0, n] : [right]
                default: return []
                }
            })
        }
        var placed = edits
        for index in placed.indices {
            let edit = placed[index]
            guard edit.range.isEmpty || edit.bases.isEmpty else { continue }
            let floor = index > 0 ? ChangeReview.footprint(placed[index - 1].range).upperBound : Int.min
            let ceiling = index + 1 < placed.count ? ChangeReview.footprint(placed[index + 1].range).lowerBound : Int.max
            var left = [Edit](), right = [Edit]()
            while let next = shifted(left.last ?? edit, by: -1, reference: r), ChangeReview.footprint(next.range).lowerBound > floor { left.append(next) }
            while let next = shifted(right.last ?? edit, by: 1, reference: r), ChangeReview.footprint(next.range).upperBound < ceiling { right.append(next) }
            guard !left.isEmpty || !right.isEmpty else { continue }
            let candidates = Array(left.reversed()) + [edit] + right
            let reach = candidates[0].range.lowerBound...candidates[candidates.count - 1].range.upperBound
            let relevant = located.filter { $0.bonds.contains(where: reach.contains) }.map(\.location)
            func clean(_ candidate: Edit) -> Bool { !relevant.contains { lands(candidate, on: $0, molecule: molecule) } }
            if !clean(edit), let better = candidates.first(where: clean) { placed[index] = better }
        }
        return placed
    }

    /// The equivalent placement one base to the left (`-1`) or right (`+1`) in the reference, if any.
    /// Never wraps: a circular change that could slide across the origin is not eligible to stage.
    static func shifted(_ edit: Edit, by step: Int, reference r: [UInt8]) -> Edit? {
        let a = edit.range.lowerBound, k = edit.range.count, n = r.count
        if k > 0 {
            if step < 0 { guard a > 0, r[a - 1] == r[a + k - 1] else { return nil } }
            else { guard a + k < n, r[a] == r[a + k] else { return nil } }
            return Edit(range: (a + step)..<(a + k + step), bases: "")
        }
        var s = Array(edit.bases.utf8)
        guard let first = s.first, let last = s.last else { return nil }
        if step < 0 {
            guard a > 0, r[a - 1] == last else { return nil }
            s = [r[a - 1]] + s.dropLast()
        } else {
            guard a < n, r[a] == first else { return nil }
            s = Array(s.dropFirst()) + [r[a]]
        }
        return Edit(range: (a + step)..<(a + step), bases: String(decoding: s, as: UTF8.self))
    }

    /// Whether the edit, applied alone, lands on a boundary of `location` (see the type's rules).
    static func lands(_ edit: Edit, on location: FeatureLocation, molecule: MoleculeShape) -> Bool {
        let a = edit.range.lowerBound, b = edit.range.upperBound
        switch LocationTransform.replace(location, a: a, b: b, m: edit.bases.utf8.count, molecule: molecule, extend: false) {
        case .removed: return true
        case .blocked: return false // blocked by any placement
        case let .kept(_, effects, _):
            return !effects.isDisjoint(with: [.trimmed, .partsRemoved, .flankChanged]) ||
                (a == b && LocationTransform.isExtendable(location, bond: a, molecule: molecule))
        }
    }
}

// MARK: - Provenance

/// The evidence of an `accept_changes` version, the one canonical model from staging to the stored
/// operation record (`DNAChangeRecord.accepted`, canonical JSON with sorted keys). Staging binds the
/// reference's identity and DNA checksum; the commit binds `reference.versionID` to the predecessor.
/// Its edit script is `script`; history validation checks it with `validate(predecessor:)`.
public struct AcceptedChangesProvenance: Codable, Sendable, Equatable {
    public struct Reference: Codable, Sendable, Equatable {
        /// The comparison's reference identity (the record ID for `ComparisonInput(record:)`).
        public let id: String
        /// The record version the changes were accepted on: the predecessor of the `accept_changes`
        /// version. Nil only before commit.
        public let versionID: String?
        public let name: String
        /// SHA-256 of the reference DNA the changes were staged against.
        public let sha256: String
        public let length: Int
        public let topology: Topology
    }
    public struct ExcludedRead: Codable, Sendable, Equatable {
        public let queryID: String
        public let name: String
        public let reason: ChangeReview.Read.Exclusion
    }
    public let reference: Reference
    public let method: ComparisonMethod
    /// Ordered by position.
    public let changes: [AcceptedChangeRecord]
    public let excludedReads: [ExcludedRead]
}

/// One accepted change and the reads that support it.
public struct AcceptedChangeRecord: Codable, Sendable, Equatable {
    /// Index of its primitive in the version's edit script.
    public let step: Int
    /// The applied edit: zero-based, half-open reference interval (empty for an insertion at bond
    /// `start`), the bases it replaces and its replacement, exactly as in the script.
    public let start: Int
    public let end: Int
    public let referenceBases: String
    public let replacement: String
    public let kind: ChangeProposal.Kind
    /// The canonical (left-normalized) placement the review grouped reads by: the same length at
    /// `canonicalStart`. It differs from the applied one only for an indel placed off a feature boundary.
    public let canonicalStart: Int
    public let canonicalReplacement: String
    /// Reference bases spanned by every equivalent placement, where coverage and contradiction were judged
    /// (for an insertion, `windowStart...windowEnd` are its bonds).
    public let windowStart: Int
    public let windowEnd: Int
    /// Whether a supporting read placed or spelled it differently before normalization.
    public let canonicalized: Bool
    /// Counted reads showing exactly this change.
    public let support: Int
    /// Counted reads spanning it: support + contradiction + differing + ambiguous.
    public let coverage: Int
    /// Covering reads showing the reference allele.
    public let contradiction: Int
    public let differing: Int
    public let ambiguous: Int
    public let reads: [ReadProvenance]
}

/// A supporting read: identity, checksums, orientation and where it shows the change.
public struct ReadProvenance: Codable, Sendable, Equatable {
    /// Session identity of the compared query.
    public let queryID: String
    public let name: String
    /// File name and record ordinal, or the SeqDeck record.
    public let source: String
    /// SHA-256 of the source file bytes.
    public let sourceSHA256: String
    /// SHA-256 of the read's DNA.
    public let sequenceSHA256: String
    /// `forward` or `reverse`.
    public let orientation: String
    /// `whole` or `partial`.
    public let intent: String
    /// Original zero-based, half-open query coordinates; empty at the query bond of a deletion.
    public let queryStart: Int
    public let queryEnd: Int
    /// The read's own alignment event in reference coordinates, before normalization.
    public let placedStart: Int
    public let placedEnd: Int
    public let placementSearchLimited: Bool

    init(_ support: ChangeSupport, comparison: SequenceComparison) {
        queryID = comparison.query.id; name = comparison.query.name; source = comparison.query.source
        sourceSHA256 = comparison.query.sourceSHA256; sequenceSHA256 = comparison.query.sha256
        orientation = comparison.orientation == .reverse ? "reverse" : "forward"
        intent = comparison.intent == .partial ? "partial" : "whole"
        queryStart = support.queryRange.lowerBound; queryEnd = support.queryRange.upperBound
        placedStart = support.placedRange.lowerBound; placedEnd = support.placedRange.upperBound
        placementSearchLimited = comparison.placementSearchLimited
    }
}

/// The comparison engine and aggregation settings that produced accepted changes.
public struct ComparisonMethod: Codable, Sendable, Equatable {
    public let version: Int
    public let placement: String
    public let scoring: String
    public let aggregation: String

    public static let current = ComparisonMethod(version: 1,
        placement: "Edlib 1.3.9.post1 discovery within 30% unit edits; KSW2 global affine refinement; both orientations",
        scoring: "match 0, mismatch \(AffineAlignment.mismatch), gap of k bases \(AffineAlignment.opening - AffineAlignment.extensionCost) + k; IUPAC compared literally",
        aggregation: "per-base substitutions merged when every read agrees; indels left-normalized through unchanged read bases, never across the circular origin; only uniquely placed reads count")
}
