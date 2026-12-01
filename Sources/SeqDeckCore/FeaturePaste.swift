import Foundation

/// One contiguous region of a source record version (it may cross a circular origin).
/// Feature-carrying paste refuses multi-range selections.
public struct PasteSource: Equatable, Sendable {
    public let recordID: String
    public let versionID: String
    public let content: RecordVersionContent
    public let region: SequenceRegion
    public init(recordID: String, versionID: String, content: RecordVersionContent, region: SequenceRegion) {
        self.recordID = recordID; self.versionID = versionID; self.content = content; self.region = region
    }
}

public struct PasteOptions: Equatable, Hashable, Codable, Sendable {
    public var reverseComplement: Bool
    /// Carry partly overlapping features under the trim rule (off by default).
    public var includeClipped: Bool
    /// Carry `source` features (off by default).
    public var includeSourceFeatures: Bool
    public init(reverseComplement: Bool = false, includeClipped: Bool = false, includeSourceFeatures: Bool = false) {
        self.reverseComplement = reverseComplement; self.includeClipped = includeClipped; self.includeSourceFeatures = includeSourceFeatures
    }
}

/// Where the copied bases go: a bond (`0...n`) or a target region replaced by them.
public enum PasteTarget: Equatable, Sendable {
    case insertion(bond: Int)
    case replacement(SequenceRegion)

    func script(pasting bases: String, length: Int, topology: Topology) throws -> EditScript {
        switch self {
        case .insertion(let bond):
            return try .insertion(bases, at: bond, length: length)
        case .replacement(let region):
            guard region.length == length else { throw SeqDeckError.message("The paste target does not match this sequence.") }
            return try .replacement(of: region, with: bases, topology: topology)
        }
    }
}

public struct CarriedFeature: Equatable, Sendable {
    public let sourceFeatureID: String
    /// Target coordinates, a new UUID and paste provenance; ordinal after the target's features.
    public let feature: SequenceFeature
    /// Partly outside the region, carried by the "Include clipped" choice.
    public let clipped: Bool
    public let effects: Set<FeatureEditEffect>
}

/// A source feature overlapping the region that is not carried, with the reason.
public struct UncarriedFeature: Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case partlyOutside
        case sourceFeature
        /// A between-base site lies on the region boundary, where it has no flanking base.
        case siteOnBoundary
        case blocked(FeatureBlockReason)
    }
    public let feature: SequenceFeature
    public let reason: Reason
}

/// Paste with features: the target edit plus the features carried from the source.
public struct PastePlan: Equatable, Sendable {
    /// The target's own transform (`Replace(a, b, fragment)`, rotated first across an origin).
    public let edit: EditPlan
    public let sourceRecordID: String
    public let sourceVersionID: String
    public let sourceRegion: SequenceRegion
    /// The source version's content checksum, for the operation record.
    public let sourceContentSHA256: String
    public let options: PasteOptions
    /// The pasted bases (reverse-complemented when chosen).
    public let fragment: String
    public let carried: [CarriedFeature]
    public let notCarried: [UncarriedFeature]
    /// New feature ID → source feature ID.
    public var featureMap: [String: String] { Dictionary(uniqueKeysWithValues: carried.map { ($0.feature.id, $0.sourceFeatureID) }) }
    public var canCommit: Bool { edit.canCommit }
    public var needsReview: Bool { true }
    public var isNoOp: Bool { carried.isEmpty && edit.isNoOp }

    public func apply() throws -> RecordVersionContent {
        let target = try edit.apply()
        let content = FeatureTransform.content(edit.record, bases: target.bases, topology: target.topology,
                                               features: target.features + carried.map(\.feature))
        try FeatureTransform.validate(content)
        return content
    }
}

extension FeatureTransform {
    /// Plans a paste with features. Only features entirely inside the region (every local
    /// segment and site) are carried by default, as new annotations with new UUIDs; the
    /// target's own features follow the ordinary edit rules.
    /// The identity supplier is the only nondeterministic default. For preview/commit
    /// recomputation, supply the same ordered fresh IDs and retain featureMap in the
    /// operation record. Source/target IDs and collisions are refused, never merged.
    public static func planPaste(from source: PasteSource, into target: RecordVersionContent, at destination: PasteTarget,
                                 options: PasteOptions = PasteOptions(), edit editOptions: EditOptions = EditOptions(),
                                 newID: () -> String = { UUID().uuidString }) throws -> PastePlan {
        try validate(source.content)
        let sourceDNA = Array(source.content.bases.utf8), sn = sourceDNA.count
        let region = source.region, s = region.start, count = region.count
        let circular = source.content.topology == .circular
        guard region.length == sn, circular || s + count <= sn else { throw SeqDeckError.message("The copied region does not match its source sequence.") }
        var fragment = region.ranges.flatMap { sourceDNA[$0] }
        if options.reverseComplement { fragment = DNAAlphabet.reverseComplement(fragment) }
        let text = String(decoding: fragment, as: UTF8.self)
        let script = try destination.script(pasting: text, length: target.bases.utf8.count, topology: target.topology)
        let edit = try plan(record: target, edits: script, options: editOptions)
        let newDNA = Array(edit.bases.utf8), n2 = newDNA.count
        // The fragment's first base lands at the start of the (last) replacement; an
        // equal-length paste across the origin keeps it and wraps.
        var landing = 0
        if case let .replace(a, _, _)? = script.steps.first { landing = a }

        // Source coordinates → fragment coordinates 0..<count: rotate an origin-crossing
        // circular region to the start, then delete everything outside it.
        var extraction = [(DNAPrimitive, MoleculeShape)]()
        if circular {
            if s != 0 { extraction.append((.rotate(origin: s), MoleculeShape(length: sn, circular: true))) }
            if count < sn { extraction.append((.replace(start: count, end: sn, bases: ""), MoleculeShape(length: sn, circular: true))) }
        } else {
            if s + count < sn { extraction.append((.replace(start: s + count, end: sn, bases: ""), MoleculeShape(length: sn, circular: false))) }
            if s > 0 { extraction.append((.replace(start: 0, end: s, bases: ""), MoleculeShape(length: s + count, circular: false))) }
        }
        if options.reverseComplement { extraction.append((.reverseComplement, MoleculeShape(length: count, circular: false))) }

        func offset(_ bond: Int) -> Int { circular ? (bond - s + sn) % sn : bond - s }
        var carried = [CarriedFeature](), notCarried = [UncarriedFeature]()
        let firstOrdinal = edit.outcomes.filter { $0.after != nil }.count
        for feature in source.content.features {
            var leaves = [LocationTransform.Leaf]()
            _ = LocationTransform.walk(feature.location, into: &leaves)
            guard leaves.contains(where: \.isLocal) else { continue }
            if leaves.contains(where: \.isLocalUnresolved) {
                notCarried.append(UncarriedFeature(feature: feature, reason: .blocked(.unresolvedLocation))); continue
            }
            var overlaps = false, contained = true, boundarySite = false
            for leaf in leaves {
                if let span = leaf.span {
                    let covered = region.ranges.reduce(0) { total, range in
                        total + max(0, min(range.upperBound, span.end) - max(range.lowerBound, span.start))
                    }
                    overlaps = overlaps || covered > 0
                    if covered != span.end - span.start { contained = false }
                } else if case let .between(_, right) = leaf.location {
                    let bond = offset(LocationTransform.isOriginSite(leaf.location, length: sn) ? 0 : right)
                    if bond > 0 && bond < count { overlaps = true; continue }
                    contained = false
                    if bond == 0 || bond == count { boundarySite = true; overlaps = true }
                }
            }
            guard overlaps else { continue }
            if feature.type == "source" && !options.includeSourceFeatures {
                notCarried.append(UncarriedFeature(feature: feature, reason: .sourceFeature)); continue
            }
            if !contained {
                if boundarySite { notCarried.append(UncarriedFeature(feature: feature, reason: .siteOnBoundary)); continue }
                guard options.includeClipped else { notCarried.append(UncarriedFeature(feature: feature, reason: .partlyOutside)); continue }
            }
            var run = FeatureRun(feature, length: sn)
            for (primitive, molecule) in extraction { run.step(primitive, molecule: molecule, extend: false) }
            if landing + count <= n2 { run.shift(by: landing) }
            else { run.step(.rotate(origin: n2 - landing), molecule: MoleculeShape(length: n2, circular: true), extend: false) }
            let outcome = finish(run, feature, oldDNA: sourceDNA, newDNA: newDNA, keepIdentity: false) { _, _ in nil }
            guard let after = outcome.after else {
                notCarried.append(UncarriedFeature(feature: feature, reason: .blocked(outcome.blockReason ?? .unverifiable))); continue
            }
            let id = newID()
            guard let uuid = UUID(uuidString: id), !source.content.features.contains(where: { UUID(uuidString: $0.id) == uuid }),
                  !target.features.contains(where: { UUID(uuidString: $0.id) == uuid }),
                  !carried.contains(where: { UUID(uuidString: $0.feature.id) == uuid }) else {
                throw SeqDeckError.message("A pasted feature needs a new, unique UUID; nothing was changed.")
            }
            let copy = SequenceFeature(id: id, ordinal: firstOrdinal + carried.count, type: after.type, label: after.label,
                                       rawLocation: after.rawLocation, location: after.location, qualifiers: after.qualifiers,
                                       provenance: "Pasted in SeqDeck from record \(source.recordID), version \(source.versionID), feature \(feature.id)")
            carried.append(CarriedFeature(sourceFeatureID: feature.id, feature: copy, clipped: !contained, effects: outcome.effects))
        }
        return PastePlan(edit: edit, sourceRecordID: source.recordID, sourceVersionID: source.versionID, sourceRegion: region,
                         sourceContentSHA256: try VersionStorage.checksum(source.content), options: options, fragment: text,
                         carried: carried, notCarried: notCarried)
    }

    static func shifted(_ location: FeatureLocation, by offset: Int) -> FeatureLocation {
        switch location {
        case let .span(s, e, l, u): return .span(start: s + offset, end: e + offset, partialStart: l, partialEnd: u)
        case let .between(l, r): return .between(left: l + offset, right: r + offset)
        case .join(let parts): return .join(parts.map { shifted($0, by: offset) })
        case .order(let parts): return .order(parts.map { shifted($0, by: offset) })
        case .complement(let inner): return .complement(shifted(inner, by: offset))
        case .unresolved: return location
        }
    }
}

extension FeatureTransform.FeatureRun {
    /// Places fragment coordinates at `offset` in a longer molecule (a pure shift).
    mutating func shift(by offset: Int) {
        guard state == .running, offset != 0 else { return }
        if unreadableCoordinates { state = .blocked(.unreadableCoordinateQualifier); return }
        location = FeatureTransform.shifted(location, by: offset)
        for index in coordinates.indices { coordinates[index].current = FeatureTransform.shifted(coordinates[index].current, by: offset) }
        effects.insert(.relocated)
    }
}
