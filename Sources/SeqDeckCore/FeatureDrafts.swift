import Foundation

/// One continuous piece of an editable location, in biological traversal order.
/// Coordinates are one-based inclusive reference positions (`start` is the lower
/// coordinate); `start > end` crosses the origin of an explicitly circular record.
/// Partial flags follow INSDC spelling: `<` before `start`, `>` before `end`.
public struct LocationSegmentDraft: Equatable, Sendable {
    public var start: Int
    public var end: Int
    public var reverse: Bool
    public var partialStart: Bool
    public var partialEnd: Bool
    public init(start: Int, end: Int, reverse: Bool = false, partialStart: Bool = false, partialEnd: Bool = false) {
        self.start = start; self.end = end; self.reverse = reverse; self.partialStart = partialStart; self.partialEnd = partialEnd
    }
}

/// An editable view of a location made of local spans: a span, a circular origin join,
/// or a join()/order() of spans with complement on the whole expression or per piece.
/// Unresolved/remote parts and between-base sites are never represented here.
public struct LocationDraft: Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable { case join, order }
    public var segments: [LocationSegmentDraft]
    public var kind: Kind

    public init(segments: [LocationSegmentDraft], kind: Kind = .join) { self.segments = segments; self.kind = kind }

    /// Why a stored location cannot be edited as segments, or nil when it can.
    public static func readOnlyReason(_ location: FeatureLocation) -> String? {
        if location.hasUnresolvedParts { return "This location refers to remote or unresolved positions." }
        if !location.betweenSites.isEmpty { return "This location contains a between-base site (^)." }
        if location.segments.isEmpty { return "This location has no local span." }
        if Self.operators(location) == [.join, .order] { return "This location mixes join() and order()." }
        return nil
    }

    /// The segments of a stored location in traversal order, or nil when it is read-only.
    /// An origin-spanning pair of a join becomes one row whose start is after its end.
    public init?(location: FeatureLocation, length: Int, topology: Topology) {
        guard Self.readOnlyReason(location) == nil else { return nil }
        kind = Self.operators(location).contains(.order) ? .order : .join
        var rows = [LocationSegmentDraft]()
        for segment in location.segments {
            let row = LocationSegmentDraft(start: segment.range.lowerBound + 1, end: segment.range.upperBound, reverse: segment.strand == .reverse,
                                           partialStart: segment.partialLower, partialEnd: segment.partialUpper)
            if kind == .join, topology == .circular, let previous = rows.last, previous.reverse == row.reverse,
               let merged = Self.originJoin(previous, row, length: length) {
                rows[rows.count - 1] = merged
            } else { rows.append(row) }
        }
        segments = rows
    }

    /// Two consecutive traversal pieces meeting at the origin, as one crossing row.
    private static func originJoin(_ a: LocationSegmentDraft, _ b: LocationSegmentDraft, length: Int) -> LocationSegmentDraft? {
        // Forward traverses up to the last base then restarts at 1; reverse runs down to 1 then from the last base.
        let (upper, lower) = a.reverse ? (b, a) : (a, b)
        guard upper.start <= upper.end, lower.start <= lower.end, upper.end == length, lower.start == 1,
              !upper.partialEnd, !lower.partialStart, upper.start > lower.end else { return nil }
        return LocationSegmentDraft(start: upper.start, end: lower.end, reverse: a.reverse, partialStart: upper.partialStart, partialEnd: lower.partialEnd)
    }

    private static func operators(_ location: FeatureLocation) -> Set<Kind> {
        switch location {
        case .join(let parts): return parts.reduce(into: [Kind.join]) { $0.formUnion(operators($1)) }
        case .order(let parts): return parts.reduce(into: [Kind.order]) { $0.formUnion(operators($1)) }
        case .complement(let inner): return operators(inner)
        default: return []
        }
    }

    /// Canonical INSDC text: all-reverse features are `complement(join(...))` with inner
    /// spans listed so the traversal is correct; mixed strands are `join(complement(a..b),c..d)`.
    public func expression(length: Int, topology: Topology) throws -> String {
        guard length > 0 else { throw SeqDeckError.message("A location requires a nonempty sequence.") }
        guard !segments.isEmpty else { throw SeqDeckError.message("Add at least one segment.") }
        var pieces = [LocationSegmentDraft]()
        for (index, row) in segments.enumerated() {
            let label = segments.count == 1 ? "" : "Segment \(index + 1): "
            guard (1...length).contains(row.start), (1...length).contains(row.end) else {
                throw SeqDeckError.message("\(label)coordinates must be between 1 and \(length).")
            }
            if row.start <= row.end { pieces.append(row); continue }
            guard topology == .circular else { throw SeqDeckError.message("\(label)start is after end. Only circular sequences can cross the origin.") }
            guard kind == .join || segments.count == 1 else {
                throw SeqDeckError.message("\(label)an origin-crossing piece needs join(). Split it at the origin to use order().")
            }
            let head = LocationSegmentDraft(start: row.start, end: length, reverse: row.reverse, partialStart: row.partialStart)
            let tail = LocationSegmentDraft(start: 1, end: row.end, reverse: row.reverse, partialEnd: row.partialEnd)
            pieces += row.reverse ? [tail, head] : [head, tail]
        }
        func span(_ piece: LocationSegmentDraft) -> String {
            if piece.start == piece.end && !piece.partialStart && !piece.partialEnd { return "\(piece.start)" }
            return (piece.partialStart ? "<" : "") + "\(piece.start).." + (piece.partialEnd ? ">" : "") + "\(piece.end)"
        }
        // A single crossing row is always one contiguous joined span.
        let op = segments.count == 1 ? "join" : kind.rawValue
        if pieces.count == 1 { return pieces[0].reverse ? "complement(\(span(pieces[0])))" : span(pieces[0]) }
        if pieces.allSatisfy(\.reverse) { return "complement(\(op)(" + pieces.reversed().map(span).joined(separator: ",") + "))" }
        return op + "(" + pieces.map { $0.reverse ? "complement(\(span($0)))" : span($0) }.joined(separator: ",") + ")"
    }
}

/// One editable qualifier row. Untouched rows keep their exact raw text; edited or new
/// rows are rebuilt with `AnnotationForms.makeQualifier`. A nil value is a flag.
public struct QualifierDraft: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var key: String
    public var value: String?
    public let original: FeatureQualifier?
    public init(key: String, value: String?) { id = UUID(); self.key = key; self.value = value; original = nil }
    public init(_ qualifier: FeatureQualifier) { id = UUID(); key = qualifier.key; value = qualifier.value; original = qualifier }
    public var isUntouched: Bool { original.map { $0.key == key && $0.value == value } ?? false }
    public func qualifier() throws -> FeatureQualifier {
        if isUntouched, let original { return original }
        return try AnnotationForms.makeQualifier(key, value)
    }
}

extension Array where Element == QualifierDraft {
    public init(qualifiers: [FeatureQualifier]) { self = qualifiers.map(QualifierDraft.init) }
    public func qualifiers() throws -> [FeatureQualifier] { try map { try $0.qualifier() } }
    /// The first value for a key; repeated occurrences stay as separate rows.
    public func first(_ key: String) -> String? { first { $0.key == key }?.value }
    /// Sets the first occurrence, appending when absent; nil removes that occurrence.
    public mutating func setFirst(_ key: String, _ value: String?) {
        if let index = firstIndex(where: { $0.key == key }) {
            if let value { self[index].value = value } else { remove(at: index) }
        } else if let value { append(QualifierDraft(key: key, value: value)) }
    }
    /// The ApE display color convention: a forward color, and a reverse-strand color that
    /// mirrors it when the feature already carried one. nil restores the default.
    public mutating func setDisplayColor(_ hex: String?) {
        guard let hex else { removeAll { $0.key == "ApEinfo_fwdcolor" || $0.key == "ApEinfo_revcolor" }; return }
        setFirst("ApEinfo_fwdcolor", hex)
        if contains(where: { $0.key == "ApEinfo_revcolor" }) { setFirst("ApEinfo_revcolor", hex) }
    }
}

extension SequenceFeature {
    /// An edited copy keeping identity, ordinal and provenance (`reconcile` adds the edit
    /// marker). A nil location keeps the existing expression AND its exact spelling.
    public func edited(type: String, label: String, location text: String?, qualifiers: [FeatureQualifier], length: Int) throws -> SequenceFeature {
        let location = try text.map { try LocationParser.parse($0, length: length) } ?? self.location
        return replacing(type: type, label: label, rawLocation: text ?? rawLocation, location: location, qualifiers: qualifiers)
    }
}

extension AnnotationForms {
    /// `#RRGGBB` (any case), the stored display color form.
    public static func isDisplayColor(_ value: String) -> Bool {
        value.count == 7 && value.first == "#" && value.dropFirst().allSatisfy { $0.isASCII && $0.isHexDigit }
    }
    /// Location, type, frame or genetic code differs; `reconcile` then re-derives the CDS.
    public static func changesBiology(_ new: SequenceFeature, from old: SequenceFeature) -> Bool {
        new.location != old.location || new.type != old.type ||
            ["codon_start", "transl_table"].contains { key in new.qualifiers.filter { $0.key == key } != old.qualifiers.filter { $0.key == key } }
    }
    /// An explicit "refresh /translation" for a CDS whose biology is otherwise unchanged:
    /// supersedes the stored value into a note and stores the DNA-derived protein. When
    /// biology changed, `reconcile` already does this, so the feature is returned as is.
    public static func refreshingTranslation(_ feature: SequenceFeature, old: SequenceFeature?, record: DNARecord) throws -> SequenceFeature {
        guard feature.type == "CDS" else { return feature }
        if let old, changesBiology(feature, from: old) { return feature }
        if old == nil && !feature.qualifiers.contains(where: { $0.key == "translation" }) { return feature }
        guard let derived = Translation.evaluate(feature, bases: record.bases)?.derived else {
            throw SeqDeckError.message("Cannot derive this CDS reliably. Original translation was not changed.")
        }
        let protein = derived.hasSuffix("*") ? String(derived.dropLast()) : derived
        var qualifiers = feature.qualifiers.filter { $0.key != "translation" }
        let previous = feature.qualifiers.filter { $0.key == "translation" }
        guard previous.map(\.value) != [protein] else { return feature }
        for q in previous { qualifiers.append(qualifier("note", "SeqDeck previous /translation (superseded annotation): \(q.value ?? "")")) }
        if !protein.isEmpty { qualifiers.append(qualifier("translation", protein)) }
        return feature.replacing(qualifiers: qualifiers)
    }
}

/// Whole-list transforms for multi-feature operations. Each result is committed with
/// `Repository.commitAnnotations` as one version and one undo step.
public enum AnnotationBulk {
    private static func require(_ ids: Set<String>, in features: [SequenceFeature]) throws {
        guard !ids.isEmpty, ids.isSubset(of: Set(features.map(\.id))) else {
            throw SeqDeckError.message("Some selected features no longer exist; nothing was changed.")
        }
    }
    public static func deleting(_ ids: Set<String>, from features: [SequenceFeature]) throws -> [SequenceFeature] {
        try require(ids, in: features)
        return features.filter { !ids.contains($0.id) }
    }
    /// nil restores the default color (removes both ApE color qualifiers).
    public static func recoloring(_ ids: Set<String>, color hex: String?, in features: [SequenceFeature]) throws -> [SequenceFeature] {
        try require(ids, in: features)
        if let hex, !AnnotationForms.isDisplayColor(hex) { throw SeqDeckError.message("Display colors must be #RRGGBB.") }
        return try features.map { feature in
            guard ids.contains(feature.id) else { return feature }
            var drafts = [QualifierDraft](qualifiers: feature.qualifiers)
            drafts.setDisplayColor(hex)
            return feature.replacing(qualifiers: try drafts.qualifiers())
        }
    }
    /// A feature named after its old type takes the new type as its name.
    public static func retyping(_ ids: Set<String>, to type: String, in features: [SequenceFeature]) throws -> [SequenceFeature] {
        try require(ids, in: features)
        let type = type.trimmingCharacters(in: .whitespaces)
        return features.map { feature in
            guard ids.contains(feature.id), feature.type != type else { return feature }
            return feature.replacing(type: type, label: feature.label == feature.type ? type : nil)
        }
    }
}
