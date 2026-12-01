import Foundation

/// Which records a library listing shows. Every filter narrows the result.
public struct LibraryQuery: Equatable, Sendable {
    public var folderID: String?
    public var rootOnly = false
    public var trash = false
    /// With a folder: its records and those of every nested folder. With the root: all.
    public var includeSubfolders = false
    public var text = ""
    /// Also search feature qualifier values (notes, products …) and definitions.
    public var allText = false
    public var topology: Topology?
    public var minimumLength: Int?
    public var maximumLength: Int?
    public var featureType: String?
    public var modifiedSince: Date?
    /// Restricts to these records (Favorites).
    public var ids: Set<String>?
    public var scratchpad = ScratchpadScope.standard
    public init(folderID: String? = nil, rootOnly: Bool = false, trash: Bool = false, includeSubfolders: Bool = false, text: String = "", allText: Bool = false,
                topology: Topology? = nil, minimumLength: Int? = nil, maximumLength: Int? = nil, featureType: String? = nil, modifiedSince: Date? = nil, ids: Set<String>? = nil,
                scratchpad: ScratchpadScope = .standard) {
        self.folderID = folderID; self.rootOnly = rootOnly; self.trash = trash; self.includeSubfolders = includeSubfolders; self.text = text; self.allText = allText
        self.topology = topology; self.minimumLength = minimumLength; self.maximumLength = maximumLength; self.featureType = featureType
        self.modifiedSince = modifiedSince; self.ids = ids; self.scratchpad = scratchpad
    }
}

/// Whether a listing shows Scratchpad records, which are real records outside every folder.
public enum ScratchpadScope: Sendable {
    /// Live listings (All Sequences, the root, search) leave them out; Trash shows them,
    /// so a discarded Scratchpad stays visible and restorable.
    case standard
    /// Only Scratchpad records: the Scratchpad location, or with `trash` its discarded records.
    case only
    /// No Scratchpad filtering (Quick Open, explicit searches).
    case included
}

/// A record's place in the library: name, folder and Trash state. Undoing a rename,
/// move or Trash change re-applies an earlier placement after checking that the
/// later one is still current, so undo never overwrites a newer change.
public struct RecordPlacement: Equatable, Sendable {
    public let id: String
    public var name: String
    public var folderID: String?
    public var trashed: Bool
    /// Scratchpad membership. A Scratchpad record has no folder; moving one into a folder
    /// or to the root (promoting it) clears this in the same change.
    public var scratch: Bool
    public init(id: String, name: String, folderID: String?, trashed: Bool, scratch: Bool = false) {
        self.id = id; self.name = name; self.folderID = folderID; self.trashed = trashed; self.scratch = scratch
    }
}
public struct FolderPlacement: Equatable, Sendable {
    public let id: String
    public var name: String
    public var parentID: String?
    public init(id: String, name: String, parentID: String?) { self.id = id; self.name = name; self.parentID = parentID }
}
/// One undoable library operation.
public struct LibraryChange: Equatable, Sendable {
    public let name: String
    public let before: [RecordPlacement]
    public let after: [RecordPlacement]
    public let folderBefore: FolderPlacement?
    public let folderAfter: FolderPlacement?
    public init(name: String, before: [RecordPlacement] = [], after: [RecordPlacement] = [], folderBefore: FolderPlacement? = nil, folderAfter: FolderPlacement? = nil) {
        self.name = name; self.before = before; self.after = after; self.folderBefore = folderBefore; self.folderAfter = folderAfter
    }
}

extension Repository {
    public func recordPlacements(ids: [String]) throws -> [RecordPlacement] {
        try ids.map { id in
            guard let row = try db.query("""
                SELECT name, folder_id, deleted_at, EXISTS(SELECT 1 FROM scratch_records s WHERE s.record_id = records.id) AS scratch
                FROM records WHERE id = ?
                """, [.text(id)]).first else {
                throw SeqDeckError.message("A selected sequence no longer exists.")
            }
            return RecordPlacement(id: id, name: row.string("name"), folderID: row.optionalString("folder_id"), trashed: row.optionalString("deleted_at") != nil,
                                   scratch: row.int("scratch") != 0)
        }
    }
    public func folderPlacement(id: String) throws -> FolderPlacement {
        guard let row = try db.query("SELECT name, parent_id FROM folders WHERE id = ?", [.text(id)]).first else {
            throw SeqDeckError.message("The folder no longer exists.")
        }
        return FolderPlacement(id: id, name: row.string("name"), parentID: row.optionalString("parent_id"))
    }

    /// Atomically moves every record (and optionally one folder) to `targets`, provided
    /// each still matches `expected`. Names change through rename versions; folders, Trash
    /// and Scratchpad membership change in place. DNA, annotations and identities are untouched.
    public func applyPlacements(_ targets: [RecordPlacement], expecting expected: [RecordPlacement],
                                folder: FolderPlacement? = nil, expectingFolder: FolderPlacement? = nil) throws {
        guard Set(targets.map(\.id)) == Set(expected.map(\.id)), Set(targets.map(\.id)).count == targets.count, expected.count == targets.count,
              folder?.id == expectingFolder?.id else { throw SeqDeckError.message("Invalid library change.") }
        let renamed: [String: String] = try db.transaction {
            try checkExternalAnnotationWrites()
            let current = try recordPlacements(ids: expected.map(\.id))
            guard current == expected else {
                throw SeqDeckError.message("These sequences changed after this action, so it was not undone. Nothing was changed.")
            }
            if let folder, let expectingFolder {
                guard try folderPlacement(id: folder.id) == expectingFolder else {
                    throw SeqDeckError.message("This folder changed after this action, so it was not undone. Nothing was changed.")
                }
                let name = try Self.validName(folder.name)
                try requireFolderID(folder.parentID)
                var ancestor = folder.parentID, visited = Set<String>()
                while let id = ancestor {
                    guard id != folder.id, visited.insert(id).inserted else { throw SeqDeckError.message("A folder cannot be moved into itself or one of its descendants.") }
                    ancestor = try db.query("SELECT parent_id FROM folders WHERE id = ?", [.text(id)]).first?.optionalString("parent_id")
                }
                try db.execute("UPDATE folders SET name = ?, parent_id = ? WHERE id = ?", [.text(name), folder.parentID.map(SQLValue.text) ?? .null, .text(folder.id)])
            }
            var renamed = [String: String]()
            let timestamp = Self.now()
            for (target, old) in zip(targets.sorted { $0.id < $1.id }, expected.sorted { $0.id < $1.id }) {
                guard !target.scratch || target.folderID == nil else {
                    throw SeqDeckError.message("A Scratchpad record cannot also be in a folder. Nothing was changed.")
                }
                if target.scratch != old.scratch && !target.scratch {
                    try db.execute("DELETE FROM scratch_records WHERE record_id = ?", [.text(target.id)])
                }
                if target.folderID != old.folderID {
                    try requireFolderID(target.folderID)
                    try db.execute("UPDATE records SET folder_id = ? WHERE id = ?", [target.folderID.map(SQLValue.text) ?? .null, .text(target.id)])
                }
                if target.scratch != old.scratch && target.scratch {
                    try db.execute("INSERT INTO scratch_records VALUES (?, ?)", [.text(target.id), .text(timestamp)])
                }
                if target.trashed != old.trashed {
                    try db.execute("UPDATE records SET deleted_at = ? WHERE id = ?", [target.trashed ? .text(timestamp) : .null, .text(target.id)])
                }
                if target.name != old.name {
                    let name = try Self.validName(target.name)
                    let head = try VersionStorage.current(db, recordID: target.id)
                    let version = try commitVersion(current: head, content: head.content.replacing(name: name), kind: .rename)
                    renamed[target.id] = version.id
                }
            }
            return renamed
        }
        // Session state changes only after COMMIT, as for single renames and Trash.
        for (target, old) in zip(targets.sorted { $0.id < $1.id }, expected.sorted { $0.id < $1.id }) where target.trashed != old.trashed {
            discardAnnotationHistory(recordID: target.id)
        }
        for (id, versionID) in renamed { advanceAnnotationHead(recordID: id, versionID: versionID) }
    }

    /// A rename keeps the content undo history: undo never changes the name.
    func advanceAnnotationHead(recordID: String, versionID: String) {
        if var history = contentHistories[recordID] { history.headVersionID = versionID; contentHistories[recordID] = history }
    }

    private func requireFolderID(_ id: String?) throws {
        if let id, try db.query("SELECT id FROM folders WHERE id = ?", [.text(id)]).isEmpty {
            throw SeqDeckError.message("The destination folder no longer exists. Nothing was changed.")
        }
    }
}

/// Lightweight history row; payloads load individually through `version(id:)`.
public struct VersionSummary: Identifiable, Equatable, Sendable {
    public let id: String
    public let number: Int
    public let kind: RecordVersionKind
    public let createdAt: String
    public let originVersionID: String?
    public let name: String
    public let length: Int
    public let topology: Topology
    public let featureCount: Int
    public let dnaSHA256: String
}

extension Repository {
    public func versionSummaries(recordID: String) throws -> [VersionSummary] {
        try db.readSnapshot {
            _ = try VersionStorage.current(db, recordID: recordID)
            return try db.query("""
                SELECT v.id, v.number, v.kind, v.created_at, v.origin_version_id, v.name, v.length, v.topology, v.sha256,
                       (SELECT count(*) FROM version_features f WHERE f.version_id = v.id) AS feature_count
                FROM record_versions v WHERE v.record_id = ? ORDER BY v.number
                """, [.text(recordID)]).compactMap { row in
                guard let kind = RecordVersionKind(rawValue: row.string("kind")) else { return nil }
                return VersionSummary(id: row.string("id"), number: row.int("number"), kind: kind, createdAt: row.string("created_at"),
                                      originVersionID: row.optionalString("origin_version_id"), name: row.string("name"), length: row.int("length"),
                                      topology: Topology(rawValue: row.string("topology")) ?? .unknown, featureCount: row.int("feature_count"),
                                      dnaSHA256: row.string("sha256"))
            }
        }
    }
}

/// What changed between two committed versions of one record. Features are matched
/// by identity; ordinal-only moves are not changes.
public struct VersionDiff: Equatable, Sendable {
    public struct FeatureChange: Identifiable, Equatable, Sendable {
        public enum Kind: String, Sendable { case added = "Added", removed = "Removed", changed = "Changed" }
        public let id: String
        public let kind: Kind
        public let type: String
        public let label: String
        public let details: [String]
    }
    public var name: (old: String, new: String)?
    public var topology: (old: Topology, new: Topology)?
    public var length: (old: Int, new: Int)?
    public var dnaChanged = false
    public var metadataChanged = false
    /// Record notes before and after, when they differ (nil means no notes).
    public var notes: (old: String?, new: String?)?
    public var features: [FeatureChange] = []
    public var isEmpty: Bool { name == nil && topology == nil && !dnaChanged && !metadataChanged && notes == nil && features.isEmpty }
    public static func == (a: Self, b: Self) -> Bool {
        a.name?.old == b.name?.old && a.name?.new == b.name?.new && a.topology?.old == b.topology?.old && a.topology?.new == b.topology?.new &&
            a.length?.old == b.length?.old && a.length?.new == b.length?.new && a.dnaChanged == b.dnaChanged && a.metadataChanged == b.metadataChanged &&
            (a.notes == nil) == (b.notes == nil) && a.notes?.old == b.notes?.old && a.notes?.new == b.notes?.new && a.features == b.features
    }

    public static func compare(_ old: RecordVersionContent, _ new: RecordVersionContent) -> VersionDiff {
        compare(old, new, checkCancellation: {})
    }
    /// History comparisons can be abandoned when the selected version changes.
    public static func compareCancellable(_ old: RecordVersionContent, _ new: RecordVersionContent) throws -> VersionDiff {
        try compare(old, new, checkCancellation: { try Task.checkCancellation() })
    }
    private static func compare(_ old: RecordVersionContent, _ new: RecordVersionContent, checkCancellation: () throws -> Void) rethrows -> VersionDiff {
        try checkCancellation()
        var diff = VersionDiff()
        if old.name != new.name { diff.name = (old.name, new.name) }
        if old.topology != new.topology { diff.topology = (old.topology, new.topology) }
        if old.bases.utf8.count != new.bases.utf8.count { diff.length = (old.bases.utf8.count, new.bases.utf8.count) }
        diff.dnaChanged = old.bases != new.bases
        diff.metadataChanged = old.metadata != new.metadata
        if old.notes != new.notes { diff.notes = (old.notes, new.notes) }
        let before = Dictionary(old.features.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let after = Set(new.features.map(\.id))
        for (index, feature) in new.features.enumerated() {
            if index & 63 == 0 { try checkCancellation() }
            guard let previous = before[feature.id] else {
                diff.features.append(FeatureChange(id: feature.id, kind: .added, type: feature.type, label: feature.displayLabel, details: [feature.rawLocation]))
                continue
            }
            if previous == feature { continue }
            var details = [String]()
            if previous.type != feature.type { details.append("Type \(previous.type) → \(feature.type)") }
            if previous.label != feature.label { details.append("Label “\(previous.label)” → “\(feature.label)”") }
            if previous.rawLocation != feature.rawLocation { details.append("Location \(previous.rawLocation) → \(feature.rawLocation)") }
            let keys = (previous.qualifiers + feature.qualifiers).map(\.key).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            for key in keys where key != "label" {
                let a = previous.qualifiers.filter { $0.key == key }, b = feature.qualifiers.filter { $0.key == key }
                guard a != b else { continue }
                let shown = { (values: [FeatureQualifier]) in values.map { $0.value.map { clip($0) } ?? "(flag)" }.joined(separator: "; ") }
                if a.isEmpty { details.append("Added /\(key) \(shown(b))") }
                else if b.isEmpty { details.append("Removed /\(key)") }
                else { details.append("/\(key) \(shown(a)) → \(shown(b))") }
            }
            if !details.isEmpty { diff.features.append(FeatureChange(id: feature.id, kind: .changed, type: feature.type, label: feature.displayLabel, details: details)) }
        }
        for (index, feature) in old.features.enumerated() {
            if index & 63 == 0 { try checkCancellation() }
            guard !after.contains(feature.id) else { continue }
            diff.features.append(FeatureChange(id: feature.id, kind: .removed, type: feature.type, label: feature.displayLabel, details: [feature.rawLocation]))
        }
        return diff
    }
    private static func clip(_ text: String) -> String { text.count > 60 ? String(text.prefix(57)) + "…" : text }
}

/// A library record whose stored DNA matches a sequence query.
public struct LibrarySequenceMatch: Identifiable, Sendable {
    public var id: String { summary.id }
    public let summary: RecordSummary
    public let hits: Int
    public let first: MotifHit?
}

extension Repository {
    /// Searches the DNA of every record the query lists (both strands by default, across
    /// circular origins), using the same matching rules as Find in Sequence. Exact
    /// literal queries are prefiltered inside SQLite.
    public func searchLibrarySequence(_ pattern: [UInt8], options: PatternOptions, in query: LibraryQuery) throws -> [LibrarySequenceMatch] {
        guard !pattern.isEmpty else { return [] }
        var summaries = try records(matching: query)
        let plain = pattern.allSatisfy { [65, 67, 71, 84].contains($0) }
        if plain && !options.iupac && options.mismatches == 0 {
            let forward = String(decoding: pattern, as: UTF8.self), reverse = String(decoding: DNAAlphabet.reverseComplement(pattern), as: UTF8.self)
            let candidates = Set(try db.query("""
                SELECT id FROM records WHERE instr(bases, ?) > 0 OR instr(bases, ?) > 0
                   OR (topology = 'circular' AND ? > 1 AND (instr(substr(bases, -(? - 1)) || substr(bases, 1, ? - 1), ?) > 0 OR instr(substr(bases, -(? - 1)) || substr(bases, 1, ? - 1), ?) > 0))
                """, [.text(forward), .text(reverse), .integer(pattern.count), .integer(pattern.count), .integer(pattern.count), .text(forward),
                      .integer(pattern.count), .integer(pattern.count), .text(reverse)], cancellable: true).map { $0.string("id") })
            summaries = summaries.filter { candidates.contains($0.id) }
        }
        var result = [LibrarySequenceMatch]()
        for summary in summaries {
            try Task.checkCancellation()
            guard let row = try db.query("SELECT bases, topology FROM records WHERE id = ?", [.text(summary.id)]).first else { continue }
            let circular = row.string("topology") == Topology.circular.rawValue
            let dna = Array(row.string("bases").utf8)
            // PatternSearch owns length limits: a linear gapped hit may consume fewer
            // stored bases than the query, while circular hits still fit one turn.
            let found = try PatternSearch.find(pattern, in: dna, circular: circular, options: options)
            if !found.hits.isEmpty { result.append(LibrarySequenceMatch(summary: summary, hits: found.hits.count, first: found.hits.first)) }
        }
        return result
    }
}

/// A complete, contiguous feature of another library record, with its own-strand DNA.
public struct LibraryFeatureSource: Sendable {
    public let recordID: String
    public let recordName: String
    public let feature: SequenceFeature
    /// The feature's sequence read 5′→3′ on its own strand.
    public let bases: [UInt8]
}

/// A proposed feature for the target record, found as an exact copy of a library feature.
public struct AnnotationProposal: Identifiable, Sendable {
    public var id: String { feature.id }
    public let feature: SequenceFeature
    public let sourceRecordID: String
    public let sourceRecordName: String
    /// Library records carrying this identical feature (type, label and sequence).
    public let sourceCount: Int
    public let start: Int
    public let count: Int
    public let reverse: Bool
}

extension Repository {
    /// Complete features of every other live record that are at least `minimumLength`
    /// bases, one strand, contiguous (allowing a circular origin join), not partial and
    /// not `source`. One record's DNA is held at a time.
    public func libraryFeatureCatalog(excluding recordID: String, minimumLength: Int = LibraryAnnotation.minimumLength) throws -> [LibraryFeatureSource] {
        try db.readSnapshot {
            let rows = try db.query("""
                SELECT a.*, r.length AS record_length, r.name AS record_name, r.topology AS record_topology FROM features a JOIN records r ON r.id = a.record_id
                WHERE r.deleted_at IS NULL AND r.id != ? ORDER BY r.name COLLATE NOCASE, r.id, a.ordinal
                """, [.text(recordID)], cancellable: true)
            var result = [LibraryFeatureSource]()
            var index = 0
            while index < rows.count {
                try Task.checkCancellation()
                let record = rows[index].string("record_id")
                var end = index
                while end < rows.count && rows[end].string("record_id") == record { end += 1 }
                let group = Array(rows[index..<end]), length = rows[index].int("record_length"), name = rows[index].string("record_name")
                let circular = rows[index].string("record_topology") == Topology.circular.rawValue
                index = end
                let features = try Repository.decodeFeatures(group, length: length)
                let eligible = features.compactMap { feature -> (SequenceFeature, [FeatureSegment])? in
                    guard let segments = LibraryAnnotation.contiguousSegments(feature, length: length, circular: circular),
                          segments.reduce(0, { $0 + $1.range.count }) >= minimumLength else { return nil }
                    return (feature, segments)
                }
                guard !eligible.isEmpty, let basesRow = try db.query("SELECT bases FROM records WHERE id = ?", [.text(record)]).first else { continue }
                let dna = Array(basesRow.string("bases").utf8)
                for (feature, segments) in eligible {
                    var bases = [UInt8]()
                    for segment in segments {
                        let piece = Array(dna[segment.range])
                        bases += segment.strand == .reverse ? DNAAlphabet.reverseComplement(piece) : piece
                    }
                    result.append(LibraryFeatureSource(recordID: record, recordName: name, feature: feature, bases: bases))
                }
            }
            return result
        }
    }
}

/// "Annotate from My Library": exact copies of library features found in a record.
public enum LibraryAnnotation {
    public static let minimumLength = 12
    public static let maximumProposals = 2_000
    private static let k = 12

    /// Qualifiers whose values cite positions in their own record; a copy elsewhere would
    /// point at the wrong bases, so features carrying them are not proposed.
    static let positionQualifiers: Set<String> = ["transl_except", "anticodon", "rpt_unit_range", "tag_peptide"]

    /// Segments in biological order if the feature is one complete, contiguous stretch
    /// on one strand; nil otherwise (introns, order(), sites, partial or unresolved, or
    /// qualifiers citing source positions).
    static func contiguousSegments(_ feature: SequenceFeature, length: Int, circular: Bool) -> [FeatureSegment]? {
        guard feature.type != "source", !feature.location.hasUnresolvedParts, !feature.location.containsOrder,
              feature.location.betweenSites.isEmpty, !feature.qualifiers.contains(where: { positionQualifiers.contains($0.key) }) else { return nil }
        let segments = feature.location.segments
        guard !segments.isEmpty, !segments.contains(where: \.partial), Set(segments.map(\.strand)).count == 1 else { return nil }
        let reverse = segments[0].strand == .reverse
        for (a, b) in zip(segments, segments.dropFirst()) {
            let adjacent = reverse ? (a.range.lowerBound == b.range.upperBound || (circular && a.range.lowerBound == 0 && b.range.upperBound == length))
                                   : (a.range.upperBound == b.range.lowerBound || (circular && a.range.upperBound == length && b.range.lowerBound == 0))
            guard adjacent else { return nil }
        }
        guard segments.reduce(0, { $0 + $1.range.count }) <= length else { return nil }
        return segments
    }

    private static func code(_ base: UInt8) -> UInt32? {
        switch base { case 65: return 0; case 67: return 1; case 71: return 2; case 84: return 3; default: return nil }
    }

    /// Exact matches (both strands; across the origin of circular records) of each
    /// distinct library feature. Features already present with the same type or label
    /// at the same location are skipped. Proposals carry a new identity, the source
    /// qualifiers (a /translation is re-derived) and provenance naming the source.
    public static func proposals(for record: DNARecord, catalog: [LibraryFeatureSource]) throws -> [AnnotationProposal] {
        let target = Array(record.bases.utf8), n = target.count
        let circular = record.topology == .circular
        guard n >= k else { return [] }
        // Sorted 12-mer index of the forward strand.
        let mask: UInt32 = (1 << UInt32(2 * k)) - 1
        var index = [(kmer: UInt32, position: Int32)]()
        index.reserveCapacity(n)
        var value: UInt32 = 0, valid = 0
        let limit = circular ? n + k - 1 : n
        for i in 0..<limit {
            if i & 0xFFFF == 0 { try Task.checkCancellation() }
            guard let c = code(target[i % n]) else { valid = 0; continue }
            value = ((value << 2) | c) & mask; valid += 1
            if valid >= k { index.append((value, Int32((i - k + 1) % n))) }
        }
        index.sort { ($0.kmer, $0.position) < ($1.kmer, $1.position) }
        func positions(_ kmer: UInt32) throws -> ArraySlice<(kmer: UInt32, position: Int32)> {
            var low = 0, high = index.count
            while low < high { let mid = (low + high) / 2; if index[mid].kmer < kmer { low = mid + 1 } else { high = mid } }
            var end = low
            while end < index.count && index[end].kmer == kmer {
                if end & 0xFFFF == 0 { try Task.checkCancellation() }
                end += 1
            }
            return index[low..<end]
        }
        func matches(_ query: [UInt8]) throws -> [Int] {
            let m = query.count
            guard m <= n else { return [] }
            var seed: (offset: Int, kmer: UInt32)?
            var v: UInt32 = 0, run = 0
            for (i, base) in query.enumerated() {
                if i & 0x3FFF == 0 { try Task.checkCancellation() }
                guard let c = code(base) else { run = 0; continue }
                v = ((v << 2) | c) & mask; run += 1
                if run >= k { seed = (i - k + 1, v); break }
            }
            guard let seed else {
                // Literal ambiguity symbols can still match exactly, even without a
                // twelve-base A/C/G/T run. Reuse the linear-time exact search fallback.
                return try MotifSearch.find(query, in: target, circular: circular).hits
                    .lazy.filter { !$0.reverse }.prefix(50).map { $0.region.start }
            }
            var found = [Int]()
            for (i, entry) in try positions(seed.kmer).enumerated() {
                if i & 255 == 0 { try Task.checkCancellation() }
                let start = Int(entry.position) - seed.offset
                let p = circular ? ((start % n) + n) % n : start
                guard p >= 0, circular || p + m <= n else { continue }
                var equal = true
                for j in 0..<m {
                    if j & 0x3FFF == 0 { try Task.checkCancellation() }
                    if target[(p + j) % n] != query[j] { equal = false; break }
                }
                if equal && !found.contains(p) { found.append(p) }
                if found.count >= 50 { break }
            }
            return found
        }
        // One representative per identical (type, label, sequence), counting its records.
        var groups = [String: (source: LibraryFeatureSource, records: Set<String>)]()
        var order = [String]()
        for (i, source) in catalog.enumerated() {
            if i & 255 == 0 { try Task.checkCancellation() }
            let key = source.feature.type + "\u{1}" + source.feature.displayLabel + "\u{1}" + String(decoding: source.bases, as: UTF8.self)
            if groups[key] == nil { groups[key] = (source, [source.recordID]); order.append(key) } else { groups[key]!.records.insert(source.recordID) }
        }
        // Compare only proven complete contiguous locations by their traversal. Adjacent
        // join pieces may describe the same span without sharing the same segment array.
        let existing = record.features.compactMap { feature -> (String, String, Int, Int, Bool)? in
            guard let segments = contiguousSegments(feature, length: n, circular: circular) else { return nil }
            let reverse = segments[0].strand == .reverse
            let start = (reverse ? segments.last! : segments[0]).range.lowerBound
            return (feature.type, feature.displayLabel, start, segments.reduce(0) { $0 + $1.range.count }, reverse)
        }
        var result = [AnnotationProposal](), placed = Set<String>()
        for key in order {
            try Task.checkCancellation()
            let (source, records) = groups[key]!
            let reverseQuery = DNAAlphabet.reverseComplement(source.bases)
            let strands: [(Bool, [UInt8])] = reverseQuery == source.bases ? [(false, source.bases)] : [(false, source.bases), (true, reverseQuery)]
            for (reverse, query) in strands {
                for p in try matches(query) {
                    let m = query.count
                    guard let location = try? AnnotationForms.location(start: p + 1, end: (p + m - 1) % n + 1, reverse: reverse, length: n, topology: record.topology),
                          let parsed = try? LocationParser.parse(location, length: n) else { continue }
                    guard !existing.contains(where: { ($0.0 == source.feature.type || $0.1 == source.feature.displayLabel) && $0.2 == p && $0.3 == m && $0.4 == reverse }),
                          placed.insert("\(source.feature.type)|\(source.feature.displayLabel)|\(location)").inserted else { continue }
                    let others = records.count - 1
                    let provenance = "Annotated from library: exact match to ‘\(source.feature.displayLabel)’ (\(source.feature.type)) in ‘\(source.recordName)’" + (others > 0 ? " and \(others) other record\(others == 1 ? "" : "s")" : "")
                    let feature = SequenceFeature(id: UUID().uuidString, ordinal: 0, type: source.feature.type, label: source.feature.label, rawLocation: location,
                                                  location: parsed, qualifiers: source.feature.qualifiers.filter { $0.key != "translation" }, provenance: provenance)
                    // A copy the commit would refuse as a new feature (an imported ApE color
                    // name, say) is not proposed, so it cannot fail the others when added.
                    guard (try? AnnotationForms.validate(feature, old: nil, length: n)) != nil else { continue }
                    result.append(AnnotationProposal(feature: feature, sourceRecordID: source.recordID, sourceRecordName: source.recordName,
                                                     sourceCount: records.count, start: p, count: m, reverse: reverse))
                    if result.count >= maximumProposals { return sorted(result) }
                }
            }
        }
        return sorted(result)
    }
    private static func sorted(_ proposals: [AnnotationProposal]) -> [AnnotationProposal] {
        proposals.sorted { ($0.start, $0.reverse ? 1 : 0, -$0.count) < ($1.start, $1.reverse ? 1 : 0, -$1.count) }
    }
}
