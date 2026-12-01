import Foundation

/// An explicit per-insertion "Extend" choice: the feature includes the bases inserted by
/// script step `step` at its boundary. Off by default (ADR 0002 decision 3).
public struct FeatureExtension: Hashable, Comparable, Codable, Sendable {
    public let step: Int
    public let featureID: String
    public init(step: Int, featureID: String) { self.step = step; self.featureID = featureID }
    public static func < (a: Self, b: Self) -> Bool { (a.step, a.featureID) < (b.step, b.featureID) }
}

/// The user's choices for one DNA operation. Arrays are sorted; use a sorted-key encoder
/// (as version operations do) for stable JSON bytes.
public struct EditOptions: Equatable, Hashable, Sendable {
    public var extensions: Set<FeatureExtension>
    /// Features the user removes; required for every blocked feature before commit.
    public var removedFeatureIDs: Set<String>
    public init(extensions: Set<FeatureExtension> = [], removedFeatureIDs: Set<String> = []) {
        self.extensions = extensions; self.removedFeatureIDs = removedFeatureIDs
    }
}

extension EditOptions: Codable {
    private enum CodingKeys: String, CodingKey { case extensions, removedFeatureIDs }
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        extensions = Set(try container.decode([FeatureExtension].self, forKey: .extensions))
        removedFeatureIDs = Set(try container.decode([String].self, forKey: .removedFeatureIDs))
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(extensions.sorted(), forKey: .extensions)
        try container.encode(removedFeatureIDs.sorted(), forKey: .removedFeatureIDs)
    }
}

/// Display-only CDS consequences; they never change what is stored.
public struct CDSConsequence: Equatable, Sendable {
    /// Net length change of the reading frame downstream of the 5′ end, as `Δ % 3` (−2…2).
    public let frameShift: Int
    public let initiationChanged: Bool
    /// A stop codon now appears before the last codon.
    public let prematureStop: Bool
    /// The old terminal stop codon no longer exists and no other stop replaces it.
    public let lostStop: Bool
    /// Residues before the first stop, when `Translation.evaluate` can derive them.
    public let proteinLengthBefore: Int?
    public let proteinLengthAfter: Int?
}

/// What one DNA operation does to one feature.
public struct FeatureOutcome: Identifiable, Equatable, Sendable {
    public enum Status: String, Sendable { case unchanged, changed, removed, blocked }
    /// Review-sheet group, most important first.
    public enum Category: Int, Comparable, Sendable {
        case blocked, removed, trimmed, grown, basesChanged, splitAtOrigin, flankChanged, shiftedOnly, unchanged
        public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }
    public let before: SequenceFeature
    /// The committed form (final ordinal), or nil when removed or blocked.
    public let after: SequenceFeature?
    public let status: Status
    public let effects: Set<FeatureEditEffect>
    public let blockReason: FeatureBlockReason?
    /// Removed by the user's choice rather than by the edit.
    public let removedByUser: Bool
    /// For CDSs whose traversed DNA or frame changed.
    public let cds: CDSConsequence?
    public var id: String { before.id }

    public var category: Category {
        switch status {
        case .blocked: return .blocked
        case .removed: return .removed
        default: break
        }
        if effects.contains(.trimmed) { return .trimmed }
        if !effects.isDisjoint(with: [.grown, .extended]) { return .grown }
        if !effects.isDisjoint(with: [.basesRemoved, .partsRemoved, .basesSubstituted, .translationSuperseded, .translationDerived, .codonStartAdjusted]) {
            return .basesChanged
        }
        if effects.contains(.splitAtOrigin) { return .splitAtOrigin }
        if effects.contains(.flankChanged) { return .flankChanged }
        return status == .changed ? .shiftedOnly : .unchanged
    }
}

/// Features that abut one insertion without already absorbing it; each may be extended.
public struct InsertionChoice: Equatable, Sendable {
    public let step: Int
    /// The insertion bond in that step's coordinates.
    public let bond: Int
    public let featureIDs: [String]
}

public struct OriginChange: Equatable, Sendable {
    /// The old base (zero-based) that is now base 1, or nil when base 1 is new text.
    public let oldBase: Int?
    /// The script contains the prescribed Rotate/Replace pair for a length-changing
    /// origin-crossing edit. A separate Set Origin plus an unrelated edit does not qualify.
    public let sideEffect: Bool
}

/// The review model of one DNA operation, computed by the same pure function the
/// repository runs at commit. `apply()` produces the new version content.
public struct EditPlan: Equatable, Sendable {
    public let record: RecordVersionContent
    public let script: EditScript
    /// The choices actually applied: Extend choices that matched an offered insertion, and
    /// removals of features that exist.
    public let options: EditOptions
    public let bases: String
    public let topology: Topology
    /// One outcome per feature of `record`, in feature order.
    public let outcomes: [FeatureOutcome]
    public let insertionChoices: [InsertionChoice]
    public let origin: OriginChange?

    public var lengthBefore: Int { record.bases.utf8.count }
    public var lengthAfter: Int { bases.utf8.count }
    public var blocked: [FeatureOutcome] { outcomes.filter { $0.status == .blocked } }
    public var removed: [FeatureOutcome] { outcomes.filter { $0.status == .removed } }
    public var canCommit: Bool { blocked.isEmpty }
    /// An exact no-op appends no version.
    public var isNoOp: Bool { bases == record.bases && topology == record.topology && outcomes.allSatisfy { $0.after == $0.before } }

    /// The ADR's mandatory-review conditions (an Edit DNA commit always shows the sheet).
    public var needsReview: Bool {
        origin?.sideEffect == true || (record.topology == .circular && topology != .circular) ||
            outcomes.contains { outcome in
                [.blocked, .removed, .trimmed].contains(outcome.category) || (outcome.cds.map { $0.frameShift != 0 } ?? false) ||
                    !outcome.effects.isDisjoint(with: [.translationSuperseded, .translationDerived, .codonStartAdjusted])
            }
    }

    public func apply() throws -> RecordVersionContent {
        guard blocked.isEmpty else {
            throw SeqDeckError.message("\(blocked.count == 1 ? "A feature" : "\(blocked.count) features") cannot follow this edit. Remove \(blocked.count == 1 ? "it" : "them") or cancel; nothing was changed.")
        }
        let content = FeatureTransform.content(record, bases: bases, topology: topology, features: outcomes.compactMap(\.after))
        try FeatureTransform.validate(content)
        return content
    }
}

/// Plans DNA operations under ADR 0002: per-feature coordinate transforms, qualifier
/// consequences and review outcomes. Pure; the repository commits `EditPlan.apply()`.
public enum FeatureTransform {
    static let changingEffects: Set<FeatureEditEffect> = [.grown, .extended, .trimmed, .basesRemoved, .partsRemoved]
    static let exceptionKeys: Set<String> = ["transl_except", "exception", "ribosomal_slippage"]
    static let coordinateKeys: Set<String> = ["transl_except", "anticodon", "rpt_unit_range", "tag_peptide"]

    /// Plans an edit script (Edit DNA draft, Set Origin, Reverse Complement) on version content.
    public static func plan(record: RecordVersionContent, edits script: EditScript, options: EditOptions = EditOptions()) throws -> EditPlan {
        try validate(record)
        let lengths = try script.lengths(from: record.bases.utf8.count, topology: record.topology)
        let oldDNA = Array(record.bases.utf8)
        let newDNA = try script.apply(to: oldDNA, topology: record.topology)
        let circular = record.topology == .circular
        let steps = script.steps.enumerated().map { (primitive: $1, molecule: MoleculeShape(length: lengths[$0], circular: circular)) }
        var offered = [Int: [String]](), applied = Set<FeatureExtension>()
        let removals = options.removedFeatureIDs.intersection(record.features.map(\.id))
        var outcomes = [FeatureOutcome]()
        for feature in record.features {
            if removals.contains(feature.id) {
                outcomes.append(FeatureOutcome(before: feature, after: nil, status: .removed, effects: [], blockReason: nil, removedByUser: true, cds: nil))
                continue
            }
            var run = FeatureRun(feature, length: oldDNA.count)
            for (index, step) in steps.enumerated() {
                var extend = false
                if case let .replace(a, b, bases) = step.primitive, a == b, !bases.isEmpty, run.state == .running,
                   LocationTransform.isExtendable(run.location, bond: a, molecule: step.molecule) {
                    offered[index, default: []].append(feature.id)
                    let choice = FeatureExtension(step: index, featureID: feature.id)
                    if options.extensions.contains(choice) { extend = true; applied.insert(choice) }
                }
                run.step(step.primitive, molecule: step.molecule, extend: extend)
            }
            outcomes.append(finish(run, feature, oldDNA: oldDNA, newDNA: newDNA, consequence: { old, new in
                consequence(old: old, oldDNA: oldDNA, new: new, newDNA: newDNA, script: script, lengths: lengths)
            }))
        }
        let choices = offered.keys.sorted().map { step -> InsertionChoice in
            guard case let .replace(bond, _, _) = script.steps[step] else { preconditionFailure() }
            return InsertionChoice(step: step, bond: bond, featureIDs: offered[step]!)
        }
        var origin: OriginChange?
        if script.steps.contains(where: { if case .rotate = $0 { return true }; return false }) {
            let crossing = script.steps.indices.dropLast().contains { index in
                guard case .rotate(let offset) = script.steps[index],
                      case let .replace(start, end, _) = script.steps[index + 1] else { return false }
                return start == 0 && end > lengths[index] - offset && !script.steps[index + 1].isSubstitution
            }
            origin = OriginChange(oldBase: script.oldBase(atNewPosition: 0, lengths: lengths),
                                  sideEffect: crossing)
        }
        return EditPlan(record: record, script: script, options: EditOptions(extensions: applied, removedFeatureIDs: removals),
                        bases: String(decoding: newDNA, as: UTF8.self), topology: record.topology,
                        outcomes: renumbered(outcomes), insertionChoices: choices, origin: origin)
    }

    /// Set topology never changes coordinates. Circular → linear or unknown blocks an origin
    /// site (`n^1`) and flags joins across the origin, which then read as joins of the two ends.
    public static func planTopology(record: RecordVersionContent, to topology: Topology, options: EditOptions = EditOptions()) -> EditPlan {
        let n = record.bases.utf8.count
        let removals = options.removedFeatureIDs.intersection(record.features.map(\.id))
        let opening = record.topology == .circular && topology != .circular
        let outcomes = record.features.map { feature -> FeatureOutcome in
            if removals.contains(feature.id) {
                return FeatureOutcome(before: feature, after: nil, status: .removed, effects: [], blockReason: nil, removedByUser: true, cds: nil)
            }
            var leaves = [LocationTransform.Leaf]()
            let (order, joined) = LocationTransform.walk(feature.location, into: &leaves)
            let coordinateSites = FeatureRun(feature, length: n).coordinates.flatMap { $0.current.betweenSites }
            if opening && (leaves.contains(where: { LocationTransform.isOriginSite($0.location, length: n) }) ||
                           coordinateSites.contains(where: { $0.left == n - 1 && $0.right == 0 })) {
                return FeatureOutcome(before: feature, after: nil, status: .blocked, effects: [], blockReason: .originSiteNeedsCircular, removedByUser: false, cds: nil)
            }
            var effects = Set<FeatureEditEffect>()
            if opening, LocationTransform.insertionTargets(leaves, order: order, joined: joined, bond: 0,
                                                           molecule: MoleculeShape(length: n, circular: true)).junction.count > 0 {
                effects.insert(.originJoinNowEnds)
            }
            return FeatureOutcome(before: feature, after: feature, status: .unchanged, effects: effects, blockReason: nil, removedByUser: false, cds: nil)
        }
        return EditPlan(record: record, script: EditScript(), options: EditOptions(removedFeatureIDs: removals), bases: record.bases,
                        topology: topology, outcomes: renumbered(outcomes), insertionChoices: [], origin: nil)
    }

    // MARK: Per-feature run

    /// One feature (and its coordinate-bearing qualifiers) carried through the steps.
    struct FeatureRun {
        enum State: Equatable { case running, removed, blocked(FeatureBlockReason) }
        struct CoordinateQualifier {
            let index: Int
            let prefix: String, suffix: String
            let quoted: Bool
            let original: FeatureLocation
            var current: FeatureLocation
            var originMergeable = true
        }
        let original: SequenceFeature
        var location: FeatureLocation
        /// N3 may merge this location's origin junctions (`LocationTransform.originMergeable`).
        var originMergeable = true
        var state = State.running
        var effects = Set<FeatureEditEffect>()
        /// Net change at the biological 5′ end, for `/codon_start`.
        var fivePrime = 0
        var coordinates = [CoordinateQualifier]()
        var unreadableCoordinates = false
        let isException: Bool

        init(_ feature: SequenceFeature, length: Int) {
            original = feature; location = feature.location
            isException = feature.qualifiers.contains { FeatureTransform.exceptionKeys.contains($0.key) }
            for (index, qualifier) in feature.qualifiers.enumerated() where FeatureTransform.coordinateKeys.contains(qualifier.key) {
                if let parsed = Self.coordinate(qualifier, index: index, length: length) { coordinates.append(parsed) } else { unreadableCoordinates = true }
            }
        }

        /// The bounded grammar: `(pos:L,…)` for /transl_except and /anticodon; `L` for
        /// /rpt_unit_range and /tag_peptide. nil when it cannot be read.
        static func coordinate(_ qualifier: FeatureQualifier, index: Int, length: Int) -> CoordinateQualifier? {
            guard let value = qualifier.value else { return nil }
            var prefix = "", body = Substring(value), suffix = ""
            if qualifier.key == "transl_except" || qualifier.key == "anticodon" {
                guard value.hasPrefix("(pos:"), value.hasSuffix(")") else { return nil }
                let start = value.index(value.startIndex, offsetBy: 5)
                var depth = 0, end = start
                while end < value.endIndex {
                    let c = value[end]
                    if c == "(" { depth += 1 } else if c == ")" { if depth == 0 { break }; depth -= 1 } else if c == "," && depth == 0 { break }
                    end = value.index(after: end)
                }
                guard end < value.endIndex else { return nil }
                prefix = String(value[..<start]); body = value[start..<end]; suffix = String(value[end...])
            }
            guard let location = try? LocationParser.parse(String(body), length: length) else { return nil }
            var leaves = [LocationTransform.Leaf]()
            _ = LocationTransform.walk(location, into: &leaves)
            guard !leaves.contains(where: \.isLocalUnresolved), leaves.contains(where: \.isLocal) else { return nil }
            return CoordinateQualifier(index: index, prefix: prefix, suffix: suffix, quoted: qualifier.raw.hasPrefix("/\(qualifier.key)=\""),
                                       original: location, current: location)
        }

        mutating func step(_ primitive: DNAPrimitive, molecule: MoleculeShape, extend: Bool) {
            guard state == .running else { return }
            // A substitution moves nothing. Only a /translation or translation exception on a
            // partly unplaceable location blocks: whether its bases changed cannot be known.
            if primitive.isSubstitution && location.hasUnresolvedParts && (isException || original.qualifiers.contains { $0.key == "translation" }) {
                var leaves = [LocationTransform.Leaf]()
                _ = LocationTransform.walk(location, into: &leaves)
                if leaves.contains(where: \.isLocalUnresolved) { state = .blocked(.unresolvedLocation); return }
            }
            switch LocationTransform.apply(primitive, to: location, molecule: molecule, extend: extend, mergeOrigin: originMergeable) {
            case .blocked(let reason): state = .blocked(reason); return
            case .removed(let stepEffects): effects.formUnion(stepEffects); state = .removed; return
            case let .kept(newLocation, stepEffects, fivePrimeChange):
                originMergeable = LocationTransform.originMergeable(originMergeable, after: primitive, from: location, to: newLocation, molecule: molecule)
                location = newLocation; effects.formUnion(stepEffects)
                if fivePrimeChange != 0 {
                    fivePrime += fivePrimeChange
                    let frames = original.qualifiers.filter { $0.key == "codon_start" }
                    if frames.count > 1 || !frames.allSatisfy({ ["1", "2", "3"].contains($0.value ?? "") }) {
                        state = .blocked(.ambiguousCodonStart); return
                    }
                }
                if isException && !stepEffects.isDisjoint(with: FeatureTransform.changingEffects) { state = .blocked(.translationExceptionChanged); return }
            }
            let appendOnly: Bool
            if case let .replace(a, b, _) = primitive { appendOnly = a == b && a == molecule.length && !molecule.circular } else { appendOnly = false }
            if unreadableCoordinates && !appendOnly && !primitive.isSubstitution { state = .blocked(.unreadableCoordinateQualifier); return }
            for index in coordinates.indices {
                let current = coordinates[index].current, mergeable = coordinates[index].originMergeable
                switch LocationTransform.apply(primitive, to: current, molecule: molecule, mergeOrigin: mergeable) {
                case .blocked(let reason): state = .blocked(reason); return
                case .removed: state = .blocked(.coordinateQualifierChangesBases); return
                case let .kept(newLocation, stepEffects, _):
                    guard stepEffects.isDisjoint(with: FeatureTransform.changingEffects) else { state = .blocked(.coordinateQualifierChangesBases); return }
                    coordinates[index].originMergeable = LocationTransform.originMergeable(mergeable, after: primitive, from: current,
                                                                                             to: newLocation, molecule: molecule)
                    coordinates[index].current = newLocation
                }
            }
        }
    }

    /// Qualifier consequences, spelling and verification after the last step.
    static func finish(_ run: FeatureRun, _ feature: SequenceFeature, oldDNA: [UInt8], newDNA: [UInt8], keepIdentity: Bool = true,
                       consequence: (SequenceFeature, SequenceFeature) -> CDSConsequence?) -> FeatureOutcome {
        func blocked(_ reason: FeatureBlockReason) -> FeatureOutcome {
            FeatureOutcome(before: feature, after: nil, status: .blocked, effects: run.effects, blockReason: reason, removedByUser: false, cds: nil)
        }
        switch run.state {
        case .blocked(let reason): return blocked(reason)
        case .removed: return FeatureOutcome(before: feature, after: nil, status: .removed, effects: run.effects, blockReason: nil, removedByUser: false, cds: nil)
        case .running: break
        }
        let n = newDNA.count
        var effects = run.effects, qualifiers = feature.qualifiers
        for coordinate in run.coordinates where coordinate.current != coordinate.original {
            let key = qualifiers[coordinate.index].key
            let value = coordinate.prefix + coordinate.current.insdcText + coordinate.suffix
            qualifiers[coordinate.index] = coordinate.quoted ? AnnotationForms.qualifier(key, value) : FeatureQualifier(key: key, value: value, raw: "/\(key)=\(value)")
            effects.insert(.coordinateQualifiersMoved)
        }
        if run.fivePrime % 3 != 0 {
            let old = Int(feature.values("codon_start").first ?? "1") ?? 1
            let new = String(((old - 1 + run.fivePrime) % 3 + 3) % 3 + 1)
            if let index = qualifiers.firstIndex(where: { $0.key == "codon_start" }) {
                qualifiers[index] = AnnotationForms.qualifier("codon_start", new); effects.insert(.codonStartAdjusted)
            } else if feature.type == "CDS" && new != "1" {
                qualifiers.append(AnnotationForms.qualifier("codon_start", new)); effects.insert(.codonStartAdjusted)
            }
        }
        let location = run.location
        let raw = location == feature.location && !effects.contains(.coordinateQualifiersMoved) ? feature.rawLocation : location.insdcText
        guard (try? LocationParser.parse(raw, length: n)) == location,
              run.coordinates.allSatisfy({ (try? LocationParser.parse($0.current.insdcText, length: n)) == $0.current }) else {
            return blocked(.unverifiable)
        }
        // /translation survives when the traversed DNA and the frame are unchanged.
        var cds: CDSConsequence?
        // A feature no step touched keeps its traversed bases.
        if (location != feature.location || !effects.isEmpty) && (feature.type == "CDS" || run.isException || qualifiers.contains { $0.key == "translation" }) {
            func frame(_ items: [FeatureQualifier]) -> [String?] { items.filter { $0.key == "codon_start" || $0.key == "transl_table" }.map(\.value) }
            let changed = traversal(feature.location, oldDNA) != traversal(location, newDNA) || frame(feature.qualifiers) != frame(qualifiers)
            if changed && run.isException { return blocked(.translationExceptionChanged) }
            if changed {
                let previous = qualifiers.filter { $0.key == "translation" }
                qualifiers.removeAll { $0.key == "translation" }
                for q in previous { qualifiers.append(AnnotationForms.qualifier("note", "SeqDeck previous /translation (superseded annotation): \(q.value ?? "")")) }
                if !previous.isEmpty { effects.insert(.translationSuperseded) }
                let draft = feature.replacing(rawLocation: raw, location: location, qualifiers: qualifiers)
                if let derived = Translation.evaluate(draft, dna: newDNA)?.derived {
                    let protein = derived.hasSuffix("*") ? String(derived.dropLast()) : derived
                    if !protein.isEmpty { qualifiers.append(AnnotationForms.qualifier("translation", protein)); effects.insert(.translationDerived) }
                }
                if feature.type == "CDS" { cds = consequence(feature, draft) }
            }
        }
        var after = feature.replacing(rawLocation: raw, location: location, qualifiers: qualifiers)
        let changed = after != feature
        if changed && keepIdentity && !feature.provenance.contains("; edited in SeqDeck") {
            after = after.replacing(provenance: feature.provenance + "; edited in SeqDeck")
        }
        return FeatureOutcome(before: feature, after: after, status: changed ? .changed : .unchanged, effects: effects,
                              blockReason: nil, removedByUser: false, cds: cds)
    }

    /// Surviving features keep their order; ordinals close the gaps left by removals.
    static func renumbered(_ outcomes: [FeatureOutcome]) -> [FeatureOutcome] {
        var ordinal = 0
        return outcomes.map { outcome in
            guard let after = outcome.after else { return outcome }
            defer { ordinal += 1 }
            return FeatureOutcome(before: outcome.before, after: after.replacing(ordinal: ordinal), status: outcome.status, effects: outcome.effects,
                                  blockReason: outcome.blockReason, removedByUser: outcome.removedByUser, cds: outcome.cds)
        }
    }

    // MARK: DNA-derived consequences

    /// Old base positions in biological traversal order.
    static func positions(_ location: FeatureLocation) -> [Int] {
        location.segments.flatMap { $0.strand == .forward ? Array($0.range) : Array($0.range.reversed()) }
    }
    /// The feature's traversed DNA, complemented on the reverse strand.
    static func traversal(_ location: FeatureLocation, _ dna: [UInt8]) -> [UInt8] {
        location.segments.flatMap { segment in
            segment.strand == .forward ? Array(dna[segment.range]) : segment.range.reversed().map { DNAAlphabet.complement(dna[$0]) }
        }
    }

    static func consequence(old: SequenceFeature, oldDNA: [UInt8], new: SequenceFeature, newDNA: [UInt8], script: EditScript, lengths: [Int]) -> CDSConsequence? {
        // An unresolved traversal or ambiguous frame cannot establish CDS consequences.
        guard old.location.canTranslate, new.location.canTranslate,
              [old, new].allSatisfy({ feature in
                  let frames = feature.qualifiers.filter { $0.key == "codon_start" }
                  return frames.count <= 1 && frames.allSatisfy { ["1", "2", "3"].contains($0.value ?? "") }
              }) else { return nil }
        let before = Translation.evaluate(old, dna: oldDNA)?.derived, after = Translation.evaluate(new, dna: newDNA)?.derived
        func frame(_ feature: SequenceFeature) -> Int { (Int(feature.values("codon_start").first ?? "1") ?? 1) - 1 }
        let oldPositions = positions(old.location), newPositions = positions(new.location)
        // The 3′-most surviving old base shows the net indel between the frame start and it.
        var shift = 0
        let index = Dictionary(newPositions.enumerated().map { ($1, $0) }, uniquingKeysWith: { _, last in last })
        for (offset, position) in oldPositions.enumerated().reversed() {
            if let mapped = script.position(ofOldBase: position, lengths: lengths), let newOffset = index[mapped] {
                shift = (newOffset - frame(new)) - (offset - frame(old)); break
            }
        }
        func codon(_ dna: [UInt8], _ location: FeatureLocation, _ start: Int) -> [UInt8] {
            let bases = traversal(location, dna)
            return bases.count >= start + 3 ? Array(bases[start..<(start + 3)]) : []
        }
        func residues(_ protein: String?) -> Int? {
            guard let protein else { return nil }
            return protein.firstIndex(of: "*").map { protein.distance(from: protein.startIndex, to: $0) } ?? protein.count
        }
        let internalStop: (String?) -> Bool = { $0.map { $0.dropLast().contains("*") } ?? false }
        return CDSConsequence(frameShift: shift % 3,
                              initiationChanged: codon(oldDNA, old.location, frame(old)) != codon(newDNA, new.location, frame(new)),
                              prematureStop: internalStop(after) && !internalStop(before),
                              lostStop: (before?.hasSuffix("*") ?? false) && !(after?.contains("*") ?? false),
                              proteinLengthBefore: residues(before), proteinLengthAfter: residues(after))
    }

    // MARK: Content

    /// Version content after a DNA operation; name, header, metadata and notes are unchanged.
    static func content(_ record: RecordVersionContent, bases: String, topology: Topology, features: [SequenceFeature]) -> RecordVersionContent {
        record.replacing(bases: bases, topology: topology, features: features)
    }

    /// The repository's content and feature invariants, checked before any commit.
    static func validate(_ content: RecordVersionContent) throws {
        let n = content.bases.utf8.count
        try VersionStorage.validateContent(content, length: n, dnaChecksum: Repository.digest(Data(content.bases.utf8)))
        guard Set(content.features.map(\.id)).count == content.features.count else { throw SeqDeckError.message("Duplicate feature identity; nothing was changed.") }
        for (index, feature) in content.features.enumerated() {
            guard UUID(uuidString: feature.id) != nil, feature.ordinal == index, !feature.type.isEmpty,
                  (try? LocationParser.parse(feature.rawLocation, length: n)) == feature.location else {
                throw SeqDeckError.message("SeqDeck could not verify ‘\(feature.displayLabel)’ after the edit; nothing was changed.")
            }
        }
    }
}
