import Foundation

/// A feature absent from a DNA operation's result: every local base or site was deleted or
/// replaced (`blocked` is nil), or it was blocked (ADR 0002) and the user removed it.
public struct RemovedFeature: Codable, Equatable, Sendable {
    public let id: String
    public let blocked: FeatureBlockReason?
    public init(id: String, blocked: FeatureBlockReason?) { self.id = id; self.blocked = blocked }
}

/// Where a feature-carrying paste came from and how it was placed. The source is a version
/// of a record in this library unless `sourceLibraryID` names another; the copied bases are
/// the stored script's text.
public struct PasteRecord: Codable, Equatable, Sendable {
    public struct CarriedID: Codable, Equatable, Sendable {
        /// The carried copy's new UUID in this version.
        public let feature: String
        public let source: String
        public init(feature: String, source: String) { self.feature = feature; self.source = source }
    }
    /// nil for every paste committed here: the source version is in this library. A history
    /// copied without its source (a `.seqdeck` bundle, a selective restore) names the library
    /// the source IDs belong to instead. Such a source need not be present; when a version with
    /// its ID is present it is checked as for a local paste. Omitted from the JSON when nil.
    public let sourceLibraryID: String?
    public let sourceRecordID: String
    public let sourceVersionID: String
    public let sourceContentSHA256: String
    /// The copied region of the source version, zero-based; it may cross a circular origin.
    public let sourceStart: Int
    public let sourceCount: Int
    public let options: PasteOptions
    /// The target bond of an insertion; nil when the fragment replaced `targetStart`/`targetCount`.
    public let insertionBond: Int?
    public let targetStart: Int?
    public let targetCount: Int?
    /// Carried features in their committed order, with their source feature IDs.
    public let carried: [CarriedID]

    func target(length n: Int, topology: Topology) throws -> PasteTarget {
        switch (insertionBond, targetStart, targetCount) {
        case let (bond?, nil, nil): return .insertion(bond: bond)
        case let (nil, start?, count?):
            guard let region = SequenceRegion(start: start, count: count, length: n, circular: topology == .circular) else { break }
            return .replacement(region)
        default: break
        }
        throw SeqDeckError.message("The paste target does not match this sequence.")
    }
}

extension AcceptedChangesProvenance {
    /// The engine script these changes describe: one `Replace` per applied change, right to left, so
    /// each primitive keeps its reference coordinates.
    public var script: EditScript { EditScript(changes.reversed().map { .replace(start: $0.start, end: $0.end, bases: $0.replacement) }) }

    /// The canonical placements' script, which yields the same DNA.
    var canonicalScript: EditScript {
        EditScript(changes.reversed().map { .replace(start: $0.canonicalStart, end: $0.canonicalStart + $0.end - $0.start, bases: $0.canonicalReplacement) })
    }

    /// The same evidence, accepted on `versionID`.
    func accepted(on versionID: String) -> AcceptedChangesProvenance {
        let r = reference
        return AcceptedChangesProvenance(reference: Reference(id: r.id, versionID: versionID, name: r.name, sha256: r.sha256, length: r.length, topology: r.topology),
                                         method: method, changes: changes, excludedReads: excludedReads)
    }

    /// The stored invariants of an `accept_changes` record against its predecessor, checked at commit
    /// and on every history validation without the feature engine:
    /// - the reference is the predecessor: its record and version IDs, DNA checksum, length and topology;
    /// - changes are in position order with strictly ascending, non-overlapping half-step footprints
    ///   (touching is allowed; an insertion at a replaced range's edge lies outside it), and each
    ///   `step` is its index in `script`;
    /// - each change's old bases are the predecessor's, its new bases are A, C, G or T only, and its
    ///   kind matches its lengths;
    /// - support is present: at least one supporting read, each listed once, with counts that add up;
    /// - the canonical placement lies in the window with the applied one, has the same kind, and the
    ///   canonical script yields exactly the DNA of the applied script.
    func validate(predecessor: RecordVersion) throws {
        let invalid = SeqDeckError.message("The accepted changes are inconsistent with the reference or their evidence. Nothing was changed.")
        let content = predecessor.content, dna = Array(content.bases.utf8), n = dna.count
        guard reference.id == predecessor.recordID, reference.versionID == predecessor.id,
              reference.length == n, reference.topology == content.topology,
              reference.sha256 == Repository.digest(Data(content.bases.utf8)), !changes.isEmpty,
              method.version >= 1, ![method.placement, method.scoring, method.aggregation].contains(where: \.isEmpty) else { throw invalid }
        func kind(_ k: Int, _ m: Int) -> ChangeProposal.Kind { k == 0 ? .insertion : m == 0 ? .deletion : k == m ? .substitution : .replacement }
        var previous: ClosedRange<Int>?, previousCanonical: ClosedRange<Int>?, moved = false
        for (index, change) in changes.enumerated() {
            // Bounds first: stored integers are untrusted, and arithmetic on them must not overflow.
            let counts = [change.support, change.contradiction, change.differing, change.ambiguous]
            guard change.step == changes.count - 1 - index, 0 <= change.start, change.start <= change.end, change.end <= n,
                  0 <= change.windowStart, change.windowStart <= change.windowEnd, change.windowEnd <= n,
                  0 <= change.canonicalStart, change.canonicalStart <= n - (change.end - change.start),
                  counts.allSatisfy({ (0...(1 << 30)).contains($0) }) else { throw invalid }
            let k = change.end - change.start, m = change.replacement.utf8.count
            let canonical = change.canonicalStart..<(change.canonicalStart + k), window = change.windowStart...change.windowEnd
            guard Array(change.referenceBases.utf8) == Array(dna[change.start..<change.end]),
                  change.replacement.utf8.allSatisfy(DNAAlphabet.isDefinite), change.referenceBases != change.replacement,
                  change.kind == kind(k, m), change.canonicalReplacement.utf8.count == m,
                  change.canonicalReplacement.utf8.allSatisfy(DNAAlphabet.isDefinite),
                  [change.start, change.end, canonical.lowerBound, canonical.upperBound].allSatisfy(window.contains),
                  change.kind == .insertion || change.kind == .deletion ||
                    (canonical == change.start..<change.end && change.canonicalReplacement == change.replacement &&
                     change.windowStart == change.start && change.windowEnd == change.end),
                  change.support >= 1, change.reads.count == change.support, Set(change.reads.map(\.queryID)).count == change.support,
                  change.coverage == counts.reduce(0, +),
                  change.reads.allSatisfy({ read in
                      VersionOperations.isChecksum(read.sourceSHA256) && VersionOperations.isChecksum(read.sequenceSHA256) &&
                          ["forward", "reverse"].contains(read.orientation) && ["whole", "partial"].contains(read.intent) &&
                          read.queryStart >= 0 && read.queryStart <= read.queryEnd && read.placedStart <= read.placedEnd
                  }) else { throw invalid }
            let print = ChangeReview.footprint(change.start..<change.end), canonicalPrint = ChangeReview.footprint(canonical)
            guard previous.map({ $0.upperBound < print.lowerBound }) ?? true,
                  previousCanonical.map({ $0.upperBound < canonicalPrint.lowerBound }) ?? true else { throw invalid }
            previous = print; previousCanonical = canonicalPrint
            moved = moved || canonical.lowerBound != change.start || change.canonicalReplacement != change.replacement
        }
        if moved {
            guard let applied = try? script.apply(to: dna, topology: content.topology),
                  (try? canonicalScript.apply(to: dna, topology: content.topology)) == applied else { throw invalid }
        }
    }
}

/// The operation record of a DNA-changing version (`RecordVersionKind.changesDNA`): the exact
/// ADR 0002 edit script and every choice. The commit computes the content from it with the
/// feature engine; history validation replays its DNA exactly and checks feature identities
/// (`DNAReplay.verifyStored`).
public struct DNAChangeRecord: Equatable, Sendable {
    public let kind: RecordVersionKind
    public let script: EditScript
    /// The applied choices: Extend choices and the removed blocked features.
    public let options: EditOptions
    /// Features the result no longer has, in predecessor order.
    public let removed: [RemovedFeature]
    public let paste: PasteRecord?
    /// The evidence of an `accept_changes` version.
    public let accepted: AcceptedChangesProvenance?

    private struct Stored: Codable {
        var format = VersionOperation.format
        var kind: String
        var script: EditScript
        var options: EditOptions
        var removed: [RemovedFeature]
        var paste: PasteRecord?
        var accepted: AcceptedChangesProvenance?
    }

    func encoded() throws -> String {
        guard kind.changesDNA else { throw SeqDeckError.message("Invalid DNA operation kind.") }
        return try AnnotationCoding.encode(Stored(kind: kind.rawValue, script: script, options: options, removed: removed, paste: paste, accepted: accepted))
    }

    /// The caller has checked the envelope (format and kind). Only the canonical spelling is accepted.
    static func decode(_ json: String, kind: RecordVersionKind) throws -> DNAChangeRecord {
        let stored = try AnnotationCoding.decode(Stored.self, json)
        let record = DNAChangeRecord(kind: kind, script: stored.script, options: stored.options, removed: stored.removed,
                                     paste: stored.paste, accepted: stored.accepted)
        guard stored.format == VersionOperation.format, stored.kind == kind.rawValue, try record.encoded() == json else {
            throw SeqDeckError.message("Invalid operation record fields.")
        }
        return record
    }
}

/// Recomputes DNA-changing versions from their records: the single function behind both the
/// commit and history validation, so a version that would not replay is never committed.
enum DNAReplay {
    /// The content `record` produces on `predecessor`, or a thrown error when the record is
    /// not a complete, canonical description of an allowed operation. Paste sources must be
    /// versions of this library (`loadVersion`), earlier than the paste when in the same record.
    static func content(of record: DNAChangeRecord, predecessor: RecordVersion,
                        loadVersion: (String) throws -> RecordVersion?) throws -> RecordVersionContent {
        let invalid = SeqDeckError.message("A \(record.kind.rawValue) version does not replay from its predecessor.")
        let previous = predecessor.content, n = previous.bases.utf8.count
        guard (record.kind == .paste) == (record.paste != nil), (record.kind == .acceptChanges) == (record.accepted != nil) else { throw invalid }
        switch record.kind {
        case .setOrigin:
            guard previous.topology == .circular, record.script.steps.count == 1, case .rotate = record.script.steps[0] else { throw invalid }
        case .reverseComplement:
            guard record.script == .reverseComplement else { throw invalid }
        case .dnaEdit:
            guard !record.script.isEmpty else { throw invalid }
        case .acceptChanges:
            guard let accepted = record.accepted, accepted.script == record.script else { throw invalid }
            try accepted.validate(predecessor: predecessor)
        case .paste: break
        default: throw invalid
        }
        let result: RecordVersionContent, applied: EditOptions
        if let paste = record.paste {
            guard paste.sourceLibraryID == nil, let source = try loadVersion(paste.sourceVersionID), source.recordID == paste.sourceRecordID,
                  source.contentSHA256 == paste.sourceContentSHA256, source.recordID != predecessor.recordID || source.number <= predecessor.number,
                  let region = SequenceRegion(start: paste.sourceStart, count: paste.sourceCount, length: source.content.bases.utf8.count,
                                              circular: source.content.topology == .circular) else { throw invalid }
            var ids = paste.carried.map(\.feature).makeIterator()
            let plan = try FeatureTransform.planPaste(from: PasteSource(recordID: source.recordID, versionID: source.id, content: source.content, region: region),
                                                      into: previous, at: try paste.target(length: n, topology: previous.topology),
                                                      options: paste.options, edit: record.options, newID: { ids.next() ?? "" })
            guard plan.edit.script == record.script, plan.carried.map({ PasteRecord.CarriedID(feature: $0.feature.id, source: $0.sourceFeatureID) }) == paste.carried else {
                throw invalid
            }
            applied = plan.edit.options
            result = try plan.apply()
        } else {
            let plan = try FeatureTransform.plan(record: previous, edits: record.script, options: record.options)
            applied = plan.options
            result = try plan.apply()
        }
        // Without the user's removals, which features the edit removes or blocks. Exactly the
        // blocked ones may be, and must be, removed (ADR 0002 decision 7).
        let review = try FeatureTransform.plan(record: previous, edits: record.script, options: EditOptions(extensions: record.options.extensions))
        guard applied == record.options, record.options.removedFeatureIDs == Set(review.blocked.map(\.id)),
              record.removed == removedFeatures(review), result != previous else { throw invalid }
        return result
    }

    /// History validation of a committed DNA version without the feature engine. The stored
    /// script must reproduce the stored DNA exactly (the script semantics are a frozen format-1
    /// contract), and features must account for every predecessor feature: kept with the same
    /// identity, or recorded as removed. New identities come only from a paste's carried copies.
    static func verifyStored(_ record: DNAChangeRecord, predecessor: RecordVersion, content: RecordVersionContent,
                             loadVersion: (String) throws -> RecordVersion?) throws {
        let invalid = SeqDeckError.message("A \(record.kind.rawValue) version does not replay from its predecessor.")
        let previous = predecessor.content
        guard (record.kind == .paste) == (record.paste != nil), (record.kind == .acceptChanges) == (record.accepted != nil) else { throw invalid }
        switch record.kind {
        case .setOrigin:
            guard previous.topology == .circular, record.script.steps.count == 1, case .rotate = record.script.steps[0] else { throw invalid }
        case .reverseComplement:
            guard record.script == .reverseComplement else { throw invalid }
        case .dnaEdit:
            guard !record.script.isEmpty else { throw invalid }
        case .acceptChanges:
            guard let accepted = record.accepted, accepted.script == record.script else { throw invalid }
            try accepted.validate(predecessor: predecessor)
        case .paste: break
        default: throw invalid
        }
        guard content.topology == previous.topology,
              content.bases == (try record.script.apply(to: previous.bases, topology: previous.topology)),
              content.bases != previous.bases || content.features != previous.features else { throw invalid }
        let before = previous.features.map(\.id), after = content.features.map(\.id)
        let removed = record.removed.map(\.id), removedSet = Set(removed)
        var created = Set<String>()
        if let paste = record.paste {
            let inserted = record.script.steps.compactMap { step -> String? in if case let .replace(_, _, bases) = step { return bases }; return nil }.joined()
            let length = previous.bases.utf8.count
            let target = try paste.target(length: length, topology: previous.topology)
            guard inserted.utf8.count == paste.sourceCount, !inserted.isEmpty,
                  try target.script(pasting: inserted, length: length, topology: previous.topology) == record.script else { throw invalid }
            if let source = try loadVersion(paste.sourceVersionID) {
                guard source.recordID == paste.sourceRecordID, paste.sourceLibraryID.map({ UUID(uuidString: $0) != nil }) ?? true,
                      source.contentSHA256 == paste.sourceContentSHA256, source.recordID != predecessor.recordID || source.number <= predecessor.number,
                      let region = SequenceRegion(start: paste.sourceStart, count: paste.sourceCount, length: source.content.bases.utf8.count,
                                                  circular: source.content.topology == .circular) else { throw invalid }
                // The pasted text is exactly the recorded source region, oriented as recorded.
                let sourceBytes = Array(source.content.bases.utf8)
                var fragment = region.ranges.flatMap { sourceBytes[$0] }
                if paste.options.reverseComplement { fragment = DNAAlphabet.reverseComplement(fragment) }
                guard inserted == String(decoding: fragment, as: UTF8.self) else { throw invalid }
                let sourceIDs = Set(source.content.features.map(\.id))
                guard paste.carried.allSatisfy({ sourceIDs.contains($0.source) }) else { throw invalid }
            } else {
                // A source left behind by a copied history: only an explicitly foreign one may be
                // absent. The DNA above is still proven by replay; what cannot be compared is the
                // claim that the inserted text was that region of the other library's record.
                guard let library = paste.sourceLibraryID, UUID(uuidString: library) != nil,
                      UUID(uuidString: paste.sourceRecordID) != nil, UUID(uuidString: paste.sourceVersionID) != nil,
                      VersionOperations.isChecksum(paste.sourceContentSHA256), paste.sourceRecordID != predecessor.recordID,
                      paste.sourceStart >= 0,
                      paste.carried.allSatisfy({ UUID(uuidString: $0.source) != nil }) else { throw invalid }
            }
            created = Set(paste.carried.map(\.feature))
            guard created.count == paste.carried.count, created.isDisjoint(with: before) else { throw invalid }
        }
        // Removals name predecessor features, in predecessor order; the user's removals are among them.
        guard Set(removed).count == removed.count, removed == before.filter({ removedSet.contains($0) }),
              record.options.removedFeatureIDs.isSubset(of: removedSet),
              Set(after).count == after.count,
              Set(after) == Set(before).subtracting(removedSet).union(created) else { throw invalid }
    }

    static func removedFeatures(_ review: EditPlan) -> [RemovedFeature] {
        review.outcomes.compactMap { outcome in
            switch outcome.status {
            case .removed: return RemovedFeature(id: outcome.id, blocked: nil)
            case .blocked: return RemovedFeature(id: outcome.id, blocked: outcome.blockReason ?? .unverifiable)
            default: return nil
            }
        }
    }
}

/// A DNA operation on one record (ADR 0002). Feature-carrying paste and accepted comparison
/// changes have their own commit calls.
public enum DNAOperation: Equatable, Sendable {
    /// Set Origin: old base `base` (zero-based) becomes base 1. Circular records only.
    case setOrigin(base: Int)
    case reverseComplement
    /// A committed Edit DNA draft: its primitives, in order.
    case edit(EditScript)

    var kind: RecordVersionKind {
        switch self {
        case .setOrigin: return .setOrigin
        case .reverseComplement: return .reverseComplement
        case .edit: return .dnaEdit
        }
    }
    var undoName: String {
        switch self {
        case .setOrigin: return "Set Origin"
        case .reverseComplement: return "Reverse Complement"
        case .edit: return "Edit DNA"
        }
    }

    /// The edit script on `content`; an empty script is a no-op.
    public func script(on content: RecordVersionContent) throws -> EditScript {
        switch self {
        case .setOrigin(let base): return try .setOrigin(base, length: content.bases.utf8.count, topology: content.topology)
        case .reverseComplement: return .reverseComplement
        case .edit(let script): return script
        }
    }

    /// The review model the sheet shows, computed by the function the commit runs. Pure.
    public func plan(on content: RecordVersionContent, options: EditOptions = EditOptions()) throws -> EditPlan {
        try FeatureTransform.plan(record: content, edits: script(on: content), options: options)
    }
}

extension Repository {
    /// Commits a DNA operation as ONE version of its kind (`set_origin`, `reverse_complement`
    /// or `dna_edit`) and one undo step. The repository recomputes the plan from the current
    /// version; `options` carries the Extend choices and the removal of blocked features.
    /// Blocked features not listed in `options.removedFeatureIDs` throw `BlockedFeaturesError`;
    /// only blocked features may be removed. Returns the new version, or nil for an exact no-op.
    @discardableResult public func commitDNAOperation(_ operation: DNAOperation, recordID: String, expectedCurrentVersionID: String,
                                                      options: EditOptions = EditOptions()) throws -> String? {
        try commitDNAChange(recordID: recordID, expectedCurrentVersionID: expectedCurrentVersionID, name: operation.undoName, options: options) { current in
            let script = try operation.script(on: current.content)
            return script.isEmpty ? nil : (operation.kind, script, nil, nil)
        }
    }

    /// Paste with features from a region of `sourceVersionID` (any version of a record
    /// in this library) into the record's current version, as one `paste` version. Carried
    /// features get `featureIDs` in order when supplied (the preview's), otherwise fresh UUIDs.
    @discardableResult public func commitPaste(recordID: String, expectedCurrentVersionID: String, sourceVersionID: String, region: SequenceRegion,
                                               at target: PasteTarget, options: PasteOptions = PasteOptions(), edit: EditOptions = EditOptions(),
                                               featureIDs: [String]? = nil) throws -> String? {
        try commitDNAChange(recordID: recordID, expectedCurrentVersionID: expectedCurrentVersionID, name: "Paste with Features", options: edit) { current in
            let source = try VersionStorage.load(db, versionID: sourceVersionID)
            var supplied = (featureIDs ?? []).makeIterator()
            let plan = try FeatureTransform.planPaste(from: PasteSource(recordID: source.recordID, versionID: source.id, content: source.content, region: region),
                                                      into: current.content, at: target, options: options, edit: edit,
                                                      newID: { featureIDs == nil ? UUID().uuidString : supplied.next() ?? "" })
            if let featureIDs, featureIDs != plan.carried.map(\.feature.id) {
                throw SeqDeckError.message("The pasted features changed since the preview. Review the paste again; nothing was changed.")
            }
            guard !plan.isNoOp else { return nil }
            var bond: Int?, start: Int?, count: Int?
            switch target {
            case .insertion(let b): bond = b
            case .replacement(let r): start = r.start; count = r.count
            }
            let paste = PasteRecord(sourceLibraryID: nil, sourceRecordID: source.recordID, sourceVersionID: source.id, sourceContentSHA256: source.contentSHA256,
                                    sourceStart: region.start, sourceCount: region.count, options: options,
                                    insertionBond: bond, targetStart: start, targetCount: count,
                                    carried: plan.carried.map { PasteRecord.CarriedID(feature: $0.feature.id, source: $0.sourceFeatureID) })
            return (.paste, plan.edit.script, paste, nil)
        }
    }

    /// Accepts staged comparison changes as ONE `accept_changes` version and one undo step.
    ///
    /// Stage them against the record's current version (`ChangeReview.stage(_:against:)`); inside the
    /// transaction the repository requires that version's exact DNA and topology and the placement
    /// the current features give every indel, then recomputes the result with the feature engine.
    /// `options` carries Extend choices (steps of `staged.script`) and removals of blocked features;
    /// unremoved blocked features throw `BlockedFeaturesError`. The operation record stores
    /// `staged.provenance` accepted on the predecessor, validated by
    /// `AcceptedChangesProvenance.validate(predecessor:)`. Afterwards rerun the comparison
    /// (`ChangeReview.rerun(against:)`) against the new version. No verification status is created.
    @discardableResult public func commitAcceptedChanges(_ staged: StagedChangeSet, recordID: String, expectedCurrentVersionID: String,
                                                         options: EditOptions = EditOptions()) throws -> String {
        let committed = try commitDNAChange(recordID: recordID, expectedCurrentVersionID: expectedCurrentVersionID, name: staged.actionName,
                                            options: options) { current in
            guard staged.provenance.reference.id == current.recordID else { throw ChangeStagingError.referenceMismatch }
            try staged.check(target: current.content)
            let accepted = staged.provenance.accepted(on: current.id)
            try accepted.validate(predecessor: current)
            return (.acceptChanges, accepted.script, nil, accepted)
        }
        // Every staged change differs from the reference, so the DNA always changes.
        guard let committed else { throw SeqDeckError.message("The accepted changes change nothing.") }
        return committed
    }

    /// Shared by every DNA commit: refuses unremoved blocked features (listing them) and
    /// removals of unblocked ones, builds the canonical record, and commits the content
    /// `DNAReplay` computes from it, exactly what validation will recompute.
    private func commitDNAChange(recordID: String, expectedCurrentVersionID: String, name: String, options: EditOptions,
                                 build: (RecordVersion) throws -> (RecordVersionKind, EditScript, PasteRecord?, AcceptedChangesProvenance?)?) throws -> String? {
        try commitContentOperation(recordID: recordID, expectedCurrentVersionID: expectedCurrentVersionID, name: name) { current in
            guard let (kind, script, paste, accepted) = try build(current) else { return nil }
            let content = current.content
            let review = try FeatureTransform.plan(record: content, edits: script, options: EditOptions(extensions: options.extensions))
            let blocked = Set(review.blocked.map(\.id))
            guard options.removedFeatureIDs.isSubset(of: blocked) else {
                throw SeqDeckError.message("Only features blocked by this change can be removed with it. Nothing was changed.")
            }
            let remaining = review.blocked.filter { !options.removedFeatureIDs.contains($0.id) }
            guard remaining.isEmpty else {
                throw BlockedFeaturesError(features: remaining.map(\.before), reasons: remaining.map { $0.blockReason ?? .unverifiable })
            }
            let plan = try FeatureTransform.plan(record: content, edits: script, options: options)
            guard paste != nil || !plan.isNoOp else { return nil }
            let record = DNAChangeRecord(kind: kind, script: script, options: plan.options, removed: DNAReplay.removedFeatures(review),
                                         paste: paste, accepted: accepted)
            let result = try DNAReplay.content(of: record, predecessor: current) { try VersionStorage.loadIfPresent(db, versionID: $0) }
            return (result, kind, .dnaChange(record))
        }
    }
}
