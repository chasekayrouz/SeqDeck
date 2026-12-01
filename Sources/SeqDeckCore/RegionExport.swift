import Foundation

/// A feature left out of a region export. Region exports never guess a location.
public struct ExcludedFeature: Equatable, Sendable {
    public let featureID: String
    public let type: String
    public let label: String
    public let location: String
    public let reason: String
}

/// A region as a new linear molecule (never stored), with the features left out.
public struct RegionRecord: Sendable {
    public let record: DNARecord
    public let excluded: [ExcludedFeature]
    /// The source's original identity when its DNA was changed since import (ADR 0002, Consequences).
    public var derivedFrom: String? = nil
    public func genbank() throws -> Data {
        try GenBankExport.encode(record, identity: derivedFrom.map { GenBankIdentity(accession: "", version: "", derivedFrom: $0) })
    }
}

/// Exports part of a record. Regions are zero-based and may cross a circular origin;
/// text coordinates are one-based. The stored record is only read.
public enum RegionExport {
    /// INSDC text for a selection: `11..20`, or `join(95..100,1..4)` across a circular origin.
    public static func locationString(region: SequenceRegion, length: Int, topology: Topology) throws -> String {
        guard region.length == length else { throw SeqDeckError.message("The selection does not match this sequence.") }
        return try AnnotationForms.location(start: region.start + 1, end: region.endInclusive + 1, reverse: false, length: length, topology: topology)
    }

    /// Selected bases in reference order. Crossing the origin requires circular DNA.
    public static func bases(_ record: DNARecord, region: SequenceRegion) throws -> [UInt8] {
        _ = try locationString(region: region, length: record.bases.utf8.count, topology: record.topology)
        let dna = Array(record.bases.utf8)
        return region.ranges.flatMap { dna[$0] }
    }

    /// FASTA named by the source record and its one-based range. The reverse complement
    /// is labeled `complement(...)`.
    public static func fasta(_ record: DNARecord, region: SequenceRegion, reverseComplement: Bool = false) throws -> Data {
        let location = try locationString(region: region, length: record.bases.utf8.count, topology: record.topology)
        let selected = try bases(record, region: region)
        return fasta(header: record.summary.name + " " + (reverseComplement ? "complement(\(location))" : location),
                     reverseComplement ? DNAAlphabet.reverseComplement(selected) : selected)
    }

    /// The DNA-derived protein of a CDS (not its stored /translation), without a terminal stop.
    public static func proteinFASTA(feature: SequenceFeature, in record: DNARecord) throws -> Data {
        fasta(header: "\(feature.displayLabel) \(record.summary.name) \(feature.rawLocation)", Array(try protein(feature: feature, in: record).utf8))
    }

    /// The residues of `proteinFASTA(feature:in:)`, without a header.
    public static func protein(feature: SequenceFeature, in record: DNARecord) throws -> String {
        guard let derived = Translation.evaluate(feature, bases: record.bases)?.derived, !derived.isEmpty else {
            throw SeqDeckError.message("‘\(feature.displayLabel)’ cannot be translated reliably from its DNA.")
        }
        return derived.hasSuffix("*") ? String(derived.dropLast()) : derived
    }

    /// Literal standard-code translation of a selection in frame 0, 1 or 2 of either strand.
    /// Stops are `*`; no initiation codon is inferred because a selection is not a CDS.
    public static func proteinFASTA(_ record: DNARecord, region: SequenceRegion, frame: Int, reverse: Bool) throws -> Data {
        let location = try locationString(region: region, length: record.bases.utf8.count, topology: record.topology)
        let protein = try protein(record, region: region, frame: frame, reverse: reverse)
        let name = reverse ? "complement(\(location))" : location
        return fasta(header: "\(record.summary.name) \(name) frame \(reverse ? "-" : "+")\(frame + 1)", Array(protein.utf8))
    }

    /// The one-letter residues of `proteinFASTA(_:region:frame:reverse:)`, without a header.
    public static func protein(_ record: DNARecord, region: SequenceRegion, frame: Int, reverse: Bool) throws -> String {
        var dna = try bases(record, region: region)
        if reverse { dna = DNAAlphabet.reverseComplement(dna) }
        guard (0...2).contains(frame), dna.count - frame >= 3 else { throw SeqDeckError.message("Select at least one complete codon.") }
        return String(stride(from: frame, to: dna.count - 2, by: 3).map { Translation.residue(dna[$0], dna[$0 + 1], dna[$0 + 2]) })
    }

    static func fasta(header: String, _ bytes: [UInt8], width: Int = 80) -> Data {
        var output = Data(">\(header)\n".utf8)
        for offset in stride(from: 0, to: bytes.count, by: width) {
            output.append(contentsOf: bytes[offset..<min(offset + width, bytes.count)])
            output.append(10)
        }
        return output
    }

    /// The region as a new linear record. Features inside it are shifted; features
    /// crossing its ends are truncated and marked partial (`<`/`>`) on the clipped
    /// coordinate side, with a note naming the original location. A clipped CDS gets a
    /// /codon_start that keeps its frame and loses the original /translation; the
    /// exported CDS can be translated from its clipped DNA. Unplaceable features are
    /// excluded and reported.
    ///
    /// `identity` is `Repository.genBankIdentity(of:)` of the clipped version. When its DNA was
    /// changed since import, the region is described and labelled as derived from the original
    /// accession instead of as a region of it (ADR 0002, Consequences).
    public static func clip(_ record: DNARecord, region: SequenceRegion, identity: GenBankIdentity? = nil) throws -> RegionRecord {
        let length = record.bases.utf8.count
        let location = try locationString(region: region, length: length, topology: record.topology)
        let selected = try bases(record, region: region)
        let clipper = Clipper(region: region, recordName: record.summary.name, regionText: location)
        var features = [SequenceFeature](), excluded = [ExcludedFeature]()
        for feature in record.features {
            switch clipper.clip(feature) {
            case .outside: continue
            case .kept(let kept): features.append(kept.replacing(ordinal: features.count))
            case .excluded(let reason):
                excluded.append(ExcludedFeature(featureID: feature.id, type: feature.type, label: feature.displayLabel,
                                                location: feature.rawLocation, reason: reason))
            }
        }
        let name = "\(record.summary.name) \(location)"
        let derivedFrom = identity?.derivedFrom
        let source = derivedFrom.map { "derived from \($0)" }
            ?? [identity?.version ?? record.metadata?.version, identity?.accession ?? record.metadata?.accession].compactMap { $0 }.first { !$0.isEmpty }
        let definition = "Region \(location) of \(record.summary.name)" + (source.map { " (\($0))" } ?? "")
        let summary = RecordSummary(id: UUID().uuidString, folderID: nil, name: name, folderPath: "", length: selected.count,
                                    sourceName: record.summary.sourceName, importedAt: "", deletedAt: nil, currentVersionID: "",
                                    topology: .linear, featureCount: features.count, definition: definition)
        let metadata = RecordMetadata(locus: locus(record.metadata?.locus ?? record.summary.name, region: region),
                                      definition: definition, accession: "", version: "")
        return RegionRecord(record: DNARecord(summary: summary, bases: String(decoding: selected, as: UTF8.self), originalHeader: "",
                                              sha256: Repository.digest(Data(selected)),
                                              topology: .linear, metadata: metadata, features: features), excluded: excluded,
                            derivedFrom: derivedFrom)
    }

    public static func genbank(_ record: DNARecord, region: SequenceRegion, identity: GenBankIdentity? = nil) throws -> (data: Data, excluded: [ExcludedFeature]) {
        let result = try clip(record, region: region, identity: identity)
        return (try result.genbank(), result.excluded)
    }

    /// A plain LOCUS token that fits the fixed columns; GenBank export aliases longer ones.
    static func locus(_ base: String, region: SequenceRegion) -> String {
        let suffix = "_\(region.start + 1)-\(region.endInclusive + 1)"
        let token = String(base.unicodeScalars.map { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "_-.".unicodeScalars.contains($0)) ? Character($0) : "_" })
        let room = 28 - String(region.count).count - 1 - suffix.count
        return (room > 0 && !token.isEmpty ? String(token.prefix(room)) : "region") + suffix
    }

    /// One-based INSDC text for a resolved expression (the shared canonical writer).
    static func text(_ location: FeatureLocation) -> String { location.insdcText }
}

private struct Clipper {
    enum Outcome { case outside, kept(SequenceFeature), excluded(String) }
    struct Leaf { let start: Int, end: Int, lower: Bool, upper: Bool, reverse: Bool }
    /// A kept part of one span: region coordinates, source coordinates, partial sides.
    struct Piece { let range: Range<Int>, source: Range<Int>; var lower: Bool, upper: Bool }
    struct Run: Equatable { let range: Range<Int>, reverse: Bool }

    let region: SequenceRegion
    let recordName: String
    let regionText: String
    var length: Int { region.length }
    var crossesOrigin: Bool { region.start + region.count > region.length }
    /// Region ranges in source coordinates, each with the region offset of its first base.
    var windows: [(range: Range<Int>, offset: Int)] { region.ranges.enumerated().map { ($1, $0 == 0 ? 0 : length - region.start) } }

    func offset(_ position: Int) -> Int? {
        let value = (position - region.start + length) % length
        return value < region.count ? value : nil
    }
    func contains(_ position: Int) -> Bool { offset(position) != nil }

    /// Qualifiers holding base coordinates that SeqDeck does not rewrite.
    static let positional: Set<String> = ["transl_except", "anticodon", "rpt_unit_range", "tag_peptide"]

    func clip(_ feature: SequenceFeature) -> Outcome {
        let location = feature.location
        var leaves = [Leaf]()
        let (order, joined) = Self.walk(location, reverse: false, into: &leaves)
        let source = feature.type == "source"
        // A source feature describes where bases came from, not a unit with ends: clipping does not make it partial.
        var pieces = leaves.map { pieces(of: $0, mark: !source) }
        let sites = location.betweenSites
        let overlaps = pieces.contains { !$0.isEmpty } || sites.contains { contains($0.left) || contains($0.right) }
        if location.hasUnresolvedParts {
            // A local unresolved position (legacy `3.9`) may lie in the region; a remote one cannot.
            guard overlaps || Self.hasLocalUnresolved(location) else { return .outside }
            return .excluded("Its location has remote or unresolved parts, so its place in the region cannot be determined.")
        }
        guard overlaps else { return .outside }
        let complete = zip(leaves, pieces).allSatisfy { leaf, kept in kept.reduce(0) { $0 + $1.range.count } == leaf.end - leaf.start }
        if !sites.isEmpty {
            let inside = sites.allSatisfy { site in offset(site.left).map { offset(site.right) == $0 + 1 } ?? false }
            guard complete && inside else {
                return .excluded("A between-base site would need clipping or lies on the selection boundary.")
            }
        }
        if !source {
            // Where a joined neighbour falls outside, the kept piece continues outside the region.
            for (index, connected) in joined.enumerated() where connected {
                let u = order[index], v = order[index + 1]
                if !pieces[u].isEmpty && pieces[v].isEmpty {
                    if leaves[u].reverse { pieces[u][0].lower = true } else { pieces[u][pieces[u].count - 1].upper = true }
                } else if pieces[u].isEmpty && !pieces[v].isEmpty {
                    if leaves[v].reverse { pieces[v][pieces[v].count - 1].upper = true } else { pieces[v][0].lower = true }
                }
            }
        }
        var next = 0
        var clipped = RegionExport.single(rebuild(location, pieces, &next))
        // A source feature over the whole parent molecule covers the whole region, in region order.
        var wholeSource = false
        if source, case let .span(0, end, lower, upper) = location, end == length {
            clipped = .span(start: 0, end: region.count, partialStart: lower, partialEnd: upper)
            wholeSource = true
        }
        guard let clipped else { return .outside }
        // Invariant: the new location reads exactly the original's in-region bases, in its traversal order.
        var expected = [Run]()
        for index in order {
            let kept = leaves[index].reverse ? pieces[index].reversed() : pieces[index]
            expected += kept.map { Run(range: $0.source, reverse: leaves[index].reverse) }
        }
        guard wholeSource || Self.normalized(runs(of: clipped)) == Self.normalized(expected) else {
            return .excluded("SeqDeck could not verify the clipped location.")
        }
        var qualifiers = feature.qualifiers
        let identity = region.start == 0 && !crossesOrigin
        if !(complete && identity), let key = qualifiers.first(where: { Self.positional.contains($0.key) })?.key {
            return .excluded("/\(key) holds base coordinates that SeqDeck does not rewrite.")
        }
        if !complete {
            if feature.type == "CDS" {
                // Kept bases as positions in the original traversal; the frame needs one unbroken run.
                var kept = [Range<Int>](), consumed = 0
                for index in order {
                    let leaf = leaves[index]
                    for piece in pieces[index] {
                        kept.append(leaf.reverse ? (consumed + leaf.end - piece.source.upperBound)..<(consumed + leaf.end - piece.source.lowerBound)
                                                 : (consumed + piece.source.lowerBound - leaf.start)..<(consumed + piece.source.upperBound - leaf.start))
                    }
                    consumed += leaf.end - leaf.start
                }
                kept.sort { $0.lowerBound < $1.lowerBound }
                guard zip(kept, kept.dropFirst()).allSatisfy({ $0.upperBound == $1.lowerBound }), let first = kept.first?.lowerBound else {
                    return .excluded("The selection removes an internal part of this CDS, so one reading frame cannot describe the remaining pieces.")
                }
                let frames = feature.values("codon_start")
                guard frames.count <= 1, let codonStart = Int(frames.first ?? "1"), (1...3).contains(codonStart) else {
                    return .excluded("Its reading frame (/codon_start) is ambiguous, so the clipped frame cannot be set.")
                }
                let shifted = String(((codonStart - 1 - first) % 3 + 3) % 3 + 1)
                if let index = qualifiers.firstIndex(where: { $0.key == "codon_start" }) {
                    if qualifiers[index].value != shifted { qualifiers[index] = AnnotationForms.qualifier("codon_start", shifted) }
                } else if shifted != "1" { qualifiers.append(AnnotationForms.qualifier("codon_start", shifted)) }
            }
            qualifiers.removeAll { $0.key == "translation" }
            qualifiers.append(AnnotationForms.qualifier("note", "Clipped from \(recordName) \(feature.rawLocation)"))
        }
        let text = clipped == location ? feature.rawLocation : RegionExport.text(clipped)
        guard (try? LocationParser.parse(text, length: region.count)) == clipped else {
            return .excluded("SeqDeck could not verify the clipped location.")
        }
        return .kept(SequenceFeature(id: UUID().uuidString, ordinal: 0, type: feature.type, label: feature.label, rawLocation: text,
                                     location: clipped, qualifiers: qualifiers,
                                     provenance: "Region \(regionText) of ‘\(recordName)’; \(feature.provenance)"))
    }

    /// In-region parts of a span in ascending source order. A side is partial when the
    /// span continues outside the region there; original partial ends are kept.
    func pieces(of leaf: Leaf, mark: Bool) -> [Piece] {
        windows.compactMap { window -> Piece? in
            let low = max(leaf.start, window.range.lowerBound), high = min(leaf.end, window.range.upperBound)
            guard low < high else { return nil }
            let shift = window.offset - window.range.lowerBound
            return Piece(range: (low + shift)..<(high + shift), source: low..<high,
                         lower: low == leaf.start ? leaf.lower : mark && !contains(low - 1),
                         upper: high == leaf.end ? leaf.upper : mark && !contains(high))
        }.sorted { $0.source.lowerBound < $1.source.lowerBound }
    }

    /// Spans in expression order. Returns their traversal order and whether each
    /// consecutive pair is connected by `join` rather than merely listed by `order`.
    static func walk(_ location: FeatureLocation, reverse: Bool, into leaves: inout [Leaf]) -> (order: [Int], joined: [Bool]) {
        switch location {
        case let .span(start, end, lower, upper):
            leaves.append(Leaf(start: start, end: end, lower: lower, upper: upper, reverse: reverse))
            return ([leaves.count - 1], [])
        case .join(let parts), .order(let parts):
            var isJoin = false
            if case .join = location { isJoin = true }
            var order = [Int](), joined = [Bool]()
            for part in parts {
                let inner = walk(part, reverse: reverse, into: &leaves)
                if !order.isEmpty && !inner.order.isEmpty { joined.append(isJoin) }
                order += inner.order; joined += inner.joined
            }
            return (order, joined)
        case .complement(let inner):
            let result = walk(inner, reverse: !reverse, into: &leaves)
            return (result.order.reversed(), result.joined.reversed())
        case .between, .unresolved: return ([], [])
        }
    }

    /// Rebuilds the expression in region coordinates, keeping complement/order structure.
    /// Empty compounds disappear and single-member compounds unwrap.
    func rebuild(_ location: FeatureLocation, _ pieces: [[Piece]], _ next: inout Int) -> [FeatureLocation] {
        switch location {
        case .span:
            defer { next += 1 }
            return pieces[next].map { .span(start: $0.range.lowerBound, end: $0.range.upperBound, partialStart: $0.lower, partialEnd: $0.upper) }
        case let .between(left, right):
            guard let left = offset(left), let right = offset(right) else { return [] }
            return [.between(left: left, right: right)]
        case .join(let parts):
            let items = mergedAtOrigin(parts.flatMap { rebuild($0, pieces, &next) })
            return items.count > 1 ? [.join(items)] : items
        case .order(let parts):
            let items = parts.compactMap { RegionExport.single(rebuild($0, pieces, &next)) }
            return items.count > 1 ? [.order(items)] : items
        case .complement(let inner):
            return RegionExport.single(rebuild(inner, pieces, &next)).map { [.complement($0)] } ?? []
        case .unresolved: return []
        }
    }

    /// Joined pieces separated only by the source origin become one span once the
    /// region makes them adjacent (an origin-crossing feature in an origin-crossing selection).
    func mergedAtOrigin(_ items: [FeatureLocation]) -> [FeatureLocation] {
        func source(_ offset: Int) -> Int { (offset + region.start) % length }
        var result = [FeatureLocation]()
        for item in items {
            switch (result.last, item) {
            case let (.span(s1, e1, l1, false)?, .span(s2, e2, false, u2)) where e1 == s2 && source(e1 - 1) == length - 1 && source(s2) == 0:
                result[result.count - 1] = .span(start: s1, end: e2, partialStart: l1, partialEnd: u2)
            case let (.complement(.span(s1, e1, false, u1))?, .complement(.span(s2, e2, l2, false))) where e2 == s1 && source(s1) == 0 && source(e2 - 1) == length - 1:
                result[result.count - 1] = .complement(.span(start: s2, end: e1, partialStart: l2, partialEnd: u1))
            default: result.append(item)
            }
        }
        return result
    }

    /// Source-coordinate traversal of a region-coordinate location.
    func runs(of location: FeatureLocation) -> [Run] {
        let boundary = crossesOrigin ? length - region.start : region.count
        return location.segments.flatMap { segment -> [Run] in
            let r = segment.range, reverse = segment.strand == .reverse
            var parts = [Run]()
            if r.lowerBound < boundary { parts.append(Run(range: (r.lowerBound + region.start)..<(min(r.upperBound, boundary) + region.start), reverse: reverse)) }
            if r.upperBound > boundary { parts.append(Run(range: (max(r.lowerBound, boundary) - boundary)..<(r.upperBound - boundary), reverse: reverse)) }
            return reverse ? parts.reversed() : parts
        }
    }

    /// Merges runs that continue each other in traversal direction.
    static func normalized(_ runs: [Run]) -> [Run] {
        var result = [Run]()
        for run in runs {
            if let last = result.last, last.reverse == run.reverse,
               run.reverse ? last.range.lowerBound == run.range.upperBound : last.range.upperBound == run.range.lowerBound {
                result[result.count - 1] = Run(range: min(last.range.lowerBound, run.range.lowerBound)..<max(last.range.upperBound, run.range.upperBound), reverse: run.reverse)
            } else { result.append(run) }
        }
        return result
    }

    static func hasLocalUnresolved(_ location: FeatureLocation) -> Bool {
        switch location {
        case .unresolved(let text): return !text.contains(":")
        case .join(let parts), .order(let parts): return parts.contains(where: hasLocalUnresolved)
        case .complement(let inner): return hasLocalUnresolved(inner)
        default: return false
        }
    }
}

extension RegionExport {
    static func single(_ items: [FeatureLocation]) -> FeatureLocation? { items.count > 1 ? .join(items) : items.first }
}
