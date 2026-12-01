import Foundation

/// How a version came about, beyond its content: the immutable `version_operations` row
/// of schema 4. It is stored as canonical JSON (sorted keys) carrying `"format": 1` and a
/// `"kind"` equal to the version's kind, with its SHA-256. Kinds without a row (migration,
/// rename, annotation, restore, notes) are described completely by content and predecessor.
public enum VersionOperation: Equatable, Sendable {
    /// Version 1 of an import that declared a topology or came from pasted text.
    case imported(ImportOrigin)
    /// Version 1 of a duplicate: the source version and the new → source feature-ID map.
    case duplicate(SourceCopy)
    /// Version 1 of a `.seqdeck` bundle copy (bundles always import with new identities).
    case bundleImport(SourceCopy)
    case setTopology(TopologyOperation)
    case undo(ContentStep)
    case redo(ContentStep)
    /// One of the DNA-changing kinds (`RecordVersionKind.changesDNA`): the ADR 0002 edit script
    /// and choices. Validation replays the script's DNA on the predecessor without the feature engine.
    case dnaChange(DNAChangeRecord)

    /// The only operation-record format this SeqDeck reads; a larger one was written by a newer SeqDeck.
    public static let format = 1

    public var kind: RecordVersionKind {
        switch self {
        case .imported: return .imported
        case .duplicate: return .duplicate
        case .bundleImport: return .bundleImport
        case .setTopology: return .setTopology
        case .undo: return .undo
        case .redo: return .redo
        case .dnaChange(let record): return record.kind
        }
    }
}

public struct ImportOrigin: Codable, Equatable, Sendable {
    public enum Source: String, Codable, Sendable { case file, pastedText = "pasted_text" }
    public let source: Source
    /// An explicit topology for FASTA or raw text, which establish none.
    public let declaredTopology: Topology?
    public init(source: Source, declaredTopology: Topology?) { self.source = source; self.declaredTopology = declaredTopology }
}

/// Where a copied version 1 came from. Its content equals the source content after mapping
/// feature IDs back and restoring `sourceName`, which the stored checksum verifies even
/// when the source is not in this library.
public struct SourceCopy: Codable, Equatable, Sendable {
    public let sourceLibraryID: String?
    public let sourceRecordID: String
    public let sourceVersionID: String
    public let sourceContentSHA256: String
    public let sourceName: String
    /// New feature ID → source feature ID, for every feature.
    public let featureIDs: [String: String]
}

public struct TopologyOperation: Codable, Equatable, Sendable {
    public let from: Topology
    public let to: Topology
    /// Blocked features (ADR 0002) the user chose to remove, in predecessor order.
    public let removedFeatureIDs: [String]
}

/// One undo or redo of the transition `before` → `after` (after's predecessor is before).
/// The version reproduces `reproduces` (before for undo, after for redo) apart from the
/// name, which undo never changes because renaming is a library action.
public struct ContentStep: Codable, Equatable, Sendable {
    public let reproduces: String
    public let before: String
    public let after: String
}

extension VersionOperation {
    private struct Header: Decodable { let format: Int; let kind: String }
    /// Flat stored form; absent fields are omitted, so the encoding is canonical.
    private struct Stored: Codable, Equatable {
        var format = VersionOperation.format
        var kind: String
        var source: ImportOrigin.Source?
        var declaredTopology: Topology?
        var sourceLibraryID: String?
        var sourceRecordID: String?
        var sourceVersionID: String?
        var sourceContentSHA256: String?
        var sourceName: String?
        var featureIDs: [String: String]?
        var from: Topology?
        var to: Topology?
        var removedFeatureIDs: [String]?
        var reproduces: String?
        var before: String?
        var after: String?
    }

    func encoded() throws -> String {
        var stored = Stored(kind: kind.rawValue)
        switch self {
        case .imported(let origin): stored.source = origin.source; stored.declaredTopology = origin.declaredTopology
        case .duplicate(let copy), .bundleImport(let copy):
            stored.sourceLibraryID = copy.sourceLibraryID; stored.sourceRecordID = copy.sourceRecordID
            stored.sourceVersionID = copy.sourceVersionID; stored.sourceContentSHA256 = copy.sourceContentSHA256
            stored.sourceName = copy.sourceName; stored.featureIDs = copy.featureIDs
        case .setTopology(let change): stored.from = change.from; stored.to = change.to; stored.removedFeatureIDs = change.removedFeatureIDs
        case .undo(let step), .redo(let step): stored.reproduces = step.reproduces; stored.before = step.before; stored.after = step.after
        case .dnaChange(let record): return try record.encoded()
        }
        return try AnnotationCoding.encode(stored)
    }

    private static func header(_ json: String, kind: RecordVersionKind) throws -> Header {
        let header = try AnnotationCoding.decode(Header.self, json)
        guard header.format <= format else {
            throw SeqDeckError.message("A version's operation record was written by a newer SeqDeck. Update SeqDeck to open this library.")
        }
        guard header.format == format, header.kind == kind.rawValue else { throw SeqDeckError.message("Invalid operation record format or kind.") }
        return header
    }

    /// Decodes a stored record for a version of `kind`, refusing a newer format, a mismatched
    /// kind, missing or foreign fields, and any non-canonical spelling of SeqDeck's own kinds.
    static func decode(_ json: String, kind: RecordVersionKind) throws -> VersionOperation {
        _ = try header(json, kind: kind)
        if kind.changesDNA { return .dnaChange(try DNAChangeRecord.decode(json, kind: kind)) }
        let s = try AnnotationCoding.decode(Stored.self, json)
        let invalid = SeqDeckError.message("Invalid operation record fields.")
        let operation: VersionOperation
        switch kind {
        case .imported:
            guard let source = s.source else { throw invalid }
            operation = .imported(ImportOrigin(source: source, declaredTopology: s.declaredTopology))
        case .duplicate, .bundleImport:
            guard let record = s.sourceRecordID, let version = s.sourceVersionID, let checksum = s.sourceContentSHA256,
                  let name = s.sourceName, let map = s.featureIDs else { throw invalid }
            let copy = SourceCopy(sourceLibraryID: s.sourceLibraryID, sourceRecordID: record, sourceVersionID: version,
                                  sourceContentSHA256: checksum, sourceName: name, featureIDs: map)
            operation = kind == .duplicate ? .duplicate(copy) : .bundleImport(copy)
        case .setTopology:
            guard let from = s.from, let to = s.to, let removed = s.removedFeatureIDs else { throw invalid }
            operation = .setTopology(TopologyOperation(from: from, to: to, removedFeatureIDs: removed))
        case .undo, .redo:
            guard let reproduces = s.reproduces, let before = s.before, let after = s.after else { throw invalid }
            let step = ContentStep(reproduces: reproduces, before: before, after: after)
            operation = kind == .undo ? .undo(step) : .redo(step)
        default: throw SeqDeckError.message("Versions of kind \(kind.rawValue) have no operation record.")
        }
        guard try operation.encoded() == json else { throw invalid }
        return operation
    }
}

/// Kind invariants of schema 4 histories. Schema 3 kinds keep their schema 3 rules.
enum VersionOperations {
    enum Requirement { case none, optional, required }

    static func requirement(_ kind: RecordVersionKind) -> Requirement {
        switch kind {
        case .migration, .rename, .annotation, .restore, .notes: return .none
        case .imported, .undo, .redo: return .optional
        case .duplicate, .bundleImport, .setTopology, .setOrigin, .reverseComplement, .dnaEdit, .paste, .acceptChanges: return .required
        }
    }

    /// The verified operation record of a version, or nil when it has none.
    static func load(_ db: SQLite, versionID: String, kind: RecordVersionKind) throws -> VersionOperation? {
        guard let row = try db.query("SELECT operation_json, sha256 FROM version_operations WHERE version_id = ?", [.text(versionID)]).first else { return nil }
        let json = row.string("operation_json")
        guard Repository.digest(Data(json.utf8)) == row.string("sha256") else { throw SeqDeckError.message("Operation record checksum failed.") }
        return try VersionOperation.decode(json, kind: kind)
    }

    static func validate(_ db: SQLite, version: RecordVersion, predecessor: RecordVersion?) throws {
        let operation = try load(db, versionID: version.id, kind: version.kind)
        switch (requirement(version.kind), operation) {
        case (.none, _?), (.required, nil): throw SeqDeckError.message("A \(version.kind.rawValue) version has a missing or unexpected operation record.")
        default: break
        }
        let content = version.content
        let invalid = SeqDeckError.message("A \(version.kind.rawValue) version does not match its operation or predecessor.")
        func unchangedApart(from other: RecordVersionContent, topology: Bool = true) -> Bool {
            content.name == other.name && content.originalHeader == other.originalHeader && content.metadata == other.metadata &&
                content.notes == other.notes && (!topology || content.topology == other.topology)
        }
        switch version.kind {
        case .migration, .rename, .annotation, .restore:
            return
        case .imported:
            if case .imported(let origin)? = operation, let declared = origin.declaredTopology, declared != content.topology { throw invalid }
        case .duplicate, .bundleImport:
            guard predecessor == nil else { throw invalid }
            switch operation {
            case .duplicate(let copy)?, .bundleImport(let copy)?: try validateCopy(db, version: version, copy: copy)
            default: throw invalid
            }
        case .notes:
            guard let previous = predecessor?.content, content.notes != previous.notes,
                  content == previous.replacing(notes: .some(content.notes)) else { throw invalid }
        case .setTopology:
            guard let previous = predecessor?.content, case .setTopology(let change)? = operation,
                  change.from == previous.topology, change.to == content.topology, change.from != change.to,
                  content.bases == previous.bases, unchangedApart(from: previous, topology: false),
                  Set(change.removedFeatureIDs).count == change.removedFeatureIDs.count else { throw invalid }
            // A topology change never moves coordinates (ADR 0002): only the recorded features go.
            // Which features block is the commit's engine check; validation stays engine-independent.
            let removed = Set(change.removedFeatureIDs)
            guard change.removedFeatureIDs == previous.features.filter({ removed.contains($0.id) }).map(\.id),
                  content == previous.replacing(topology: change.to, features: previous.features.filter { !removed.contains($0.id) }
                    .enumerated().map { $1.replacing(ordinal: $0) }) else { throw invalid }
        case .undo, .redo:
            guard let previous = predecessor?.content else { throw invalid }
            guard let operation else {
                // A schema 3 undo or redo only edited annotations. Operation rows are
                // optional for those histories, but a change to DNA, topology or notes
                // must have its schema 4 transition even if both snapshots verify alone.
                guard content == previous.replacing(features: content.features) else { throw invalid }
                return
            }
            let step: ContentStep
            switch operation { case .undo(let s), .redo(let s): step = s; default: throw invalid }
            guard step.reproduces == (version.kind == .undo ? step.before : step.after),
                  let before = try sibling(db, step.before, of: version), let after = try sibling(db, step.after, of: version),
                  after.predecessorID == before.id else { throw invalid }
            let source = version.kind == .undo ? before : after
            guard content.name == previous.name, content == source.content.replacing(name: content.name) else { throw invalid }
        case .setOrigin, .reverseComplement, .dnaEdit, .paste, .acceptChanges:
            // The commit recomputed this content with the ADR 0002 engine. Validation (open,
            // restore) replays the stored script to prove the DNA exactly and checks feature
            // identity bookkeeping, but deliberately does not recompute features with the
            // current engine: improving the engine must never make an existing library unreadable.
            guard let predecessor, case .dnaChange(let record)? = operation, record.kind == version.kind, unchangedApart(from: predecessor.content) else {
                throw invalid
            }
            try DNAReplay.verifyStored(record, predecessor: predecessor, content: content, loadVersion: { try VersionStorage.loadIfPresent(db, versionID: $0) })
        }
    }

    /// An earlier version of the same record, or nil.
    private static func sibling(_ db: SQLite, _ id: String, of version: RecordVersion) throws -> RecordVersion? {
        guard let row = try db.query("SELECT record_id, number FROM record_versions WHERE id = ?", [.text(id)]).first,
              row.string("record_id") == version.recordID, row.int("number") < version.number else { return nil }
        return try VersionStorage.load(db, versionID: id)
    }

    private static func validateCopy(_ db: SQLite, version: RecordVersion, copy: SourceCopy) throws {
        let invalid = SeqDeckError.message("A copied record does not match its recorded source.")
        let content = version.content
        let newIDs = Set(copy.featureIDs.keys), sourceIDs = Set(copy.featureIDs.values)
        guard UUID(uuidString: copy.sourceRecordID) != nil, UUID(uuidString: copy.sourceVersionID) != nil,
              copy.sourceLibraryID.map({ UUID(uuidString: $0) != nil }) ?? true, isChecksum(copy.sourceContentSHA256),
              newIDs == Set(content.features.map(\.id)), sourceIDs.count == newIDs.count, newIDs.isDisjoint(with: sourceIDs),
              copy.sourceRecordID != version.recordID else { throw invalid }
        let features = content.features.map {
            SequenceFeature(id: copy.featureIDs[$0.id]!, ordinal: $0.ordinal, type: $0.type, label: $0.label, rawLocation: $0.rawLocation,
                            location: $0.location, qualifiers: $0.qualifiers, provenance: $0.provenance)
        }
        guard try VersionStorage.checksum(content.replacing(name: copy.sourceName, features: features)) == copy.sourceContentSHA256 else { throw invalid }
        if let source = try db.query("SELECT record_id, content_sha256 FROM record_versions WHERE id = ?", [.text(copy.sourceVersionID)]).first {
            guard source.string("record_id") == copy.sourceRecordID, source.string("content_sha256") == copy.sourceContentSHA256 else { throw invalid }
        }
        let kind = version.kind == .duplicate ? "duplicate" : "bundle_import"
        let links = try db.query("SELECT * FROM record_links WHERE record_id = ? AND kind = ?", [.text(version.recordID), .text(kind)])
        guard links.count == 1, let link = links.first, link.string("version_id") == version.id,
              link.string("source_record_id") == copy.sourceRecordID, link.string("source_version_id") == copy.sourceVersionID,
              link.string("source_content_sha256") == copy.sourceContentSHA256, link.optionalString("source_library_id") == copy.sourceLibraryID else {
            throw invalid
        }
    }

    static func isChecksum(_ text: String) -> Bool { text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
    static func isTimestamp(_ text: String) -> Bool { ISO8601DateFormatter().date(from: text) != nil }

    /// Origin links: well formed, owned by the record, and pointing at version 1. A
    /// `duplicate` link must name a `duplicate` version; at most one link of each kind.
    static func validateLinks(_ db: SQLite, recordID: String) throws {
        let invalid = SeqDeckError.message("Invalid record origin link.")
        var kinds = Set<String>()
        for link in try db.query("SELECT * FROM record_links WHERE record_id = ?", [.text(recordID)]) {
            let kind = link.string("kind")
            guard kinds.insert(kind).inserted,
                  [link.string("id"), link.string("version_id"), link.string("source_record_id"), link.string("source_version_id")].allSatisfy({ UUID(uuidString: $0) != nil }),
                  link.optionalString("source_library_id").map({ UUID(uuidString: $0) != nil }) ?? true,
                  isChecksum(link.string("source_content_sha256")), link.optionalString("source_file_sha256").map(isChecksum) ?? true,
                  isTimestamp(link.string("created_at")),
                  let target = try db.query("SELECT number, kind FROM record_versions WHERE id = ? AND record_id = ?",
                                            [.text(link.string("version_id")), .text(recordID)]).first,
                  target.int("number") == 1,
                  (kind == "backup_restore" || target.string("kind") == kind) else { throw invalid }
        }
    }

    /// Library-wide schema 4 rows: one identity, and Scratchpad records outside folders.
    static func validateLibrary(_ db: SQLite) throws {
        let identity = try db.query("SELECT * FROM library_identity")
        guard identity.count == 1, identity[0].int("singleton") == 1, UUID(uuidString: identity[0].string("id")) != nil,
              isTimestamp(identity[0].string("created_at")) else {
            throw SeqDeckError.message("The library identity is missing or invalid.")
        }
        guard try db.query("SELECT s.record_id FROM scratch_records s JOIN records r ON r.id = s.record_id WHERE r.folder_id IS NOT NULL LIMIT 1").isEmpty,
              try db.query("SELECT added_at FROM scratch_records").allSatisfy({ isTimestamp($0.string("added_at")) }) else {
            throw SeqDeckError.message("A Scratchpad record is also in a folder, or its membership is invalid.")
        }
    }
}
