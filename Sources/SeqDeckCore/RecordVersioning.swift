import Foundation

/// Enduring library identity and organization. Content belongs to RecordVersion.
public struct SequenceRecord: Identifiable, Sendable, Equatable {
    public let id: String
    public let folderID: String?
    public let importID: String
    public let createdAt: String
    public let deletedAt: String?
    public let currentVersionID: String
}

public enum RecordVersionKind: String, Sendable, CaseIterable {
    case migration, imported = "import", rename, annotation, undo, redo, restore
    /// Schema 4 kinds. `duplicate` and `bundle_import` start a history; the DNA-changing
    /// kinds follow ADR 0002 and carry an edit script in their operation record.
    case duplicate, bundleImport = "bundle_import", notes, setTopology = "set_topology"
    case setOrigin = "set_origin", reverseComplement = "reverse_complement", dnaEdit = "dna_edit", paste, acceptChanges = "accept_changes"

    /// Only these kinds may be version 1, and they may not appear later.
    public var isInitial: Bool { [.migration, .imported, .duplicate, .bundleImport].contains(self) }
    /// Kinds whose DNA is the replay of a stored ADR 0002 edit script on the predecessor.
    public var changesDNA: Bool { [.setOrigin, .reverseComplement, .dnaEdit, .paste, .acceptChanges].contains(self) }
}

/// Full committed content; folder, Trash and import timestamps are record-level.
public struct RecordVersionContent: Codable, Sendable, Equatable {
    public let name: String
    public let originalHeader: String
    public let bases: String
    public let topology: Topology
    public let metadata: RecordMetadata?
    public let features: [SequenceFeature]
    /// Free-text record notes (schema 4), stored exactly as entered; nil when there are none.
    /// Synthesized encoding omits nil, so every schema 3 content checksum is unchanged.
    public let notes: String?

    init(name: String, originalHeader: String, bases: String, topology: Topology, metadata: RecordMetadata?,
         features: [SequenceFeature], notes: String?) {
        self.name = name; self.originalHeader = originalHeader; self.bases = bases; self.topology = topology
        self.metadata = metadata; self.features = features; self.notes = notes
    }

    /// Copies every field not supplied, so no operation drops content it does not own.
    func replacing(name: String? = nil, bases: String? = nil, topology: Topology? = nil,
                   features: [SequenceFeature]? = nil, notes: String?? = nil) -> Self {
        Self(name: name ?? self.name, originalHeader: originalHeader, bases: bases ?? self.bases, topology: topology ?? self.topology,
             metadata: metadata, features: features ?? self.features, notes: notes ?? self.notes)
    }
}

public struct RecordVersion: Identifiable, Sendable, Equatable {
    public let id: String
    public let recordID: String
    public let number: Int
    public let predecessorID: String?
    public let originVersionID: String?
    public let createdAt: String
    public let kind: RecordVersionKind
    /// DNA-only checksum, distinct from the complete document checksum.
    public let sha256: String
    public let contentSHA256: String
    public let content: RecordVersionContent
}

/// Shared by migration, normal reads/writes and recovery validation; never UI SQL.
enum VersionStorage {
    static func projectedContent(_ db: SQLite, recordID: String) throws -> RecordVersionContent {
        guard let row = try db.query("SELECT * FROM records WHERE id = ?", [.text(recordID)]).first,
              let topology = Topology(rawValue: row.string("topology")) else {
            throw SeqDeckError.message("Missing or invalid record content.")
        }
        let content = RecordVersionContent(name: row.string("name"), originalHeader: row.string("original_header"),
                                          bases: row.string("bases"), topology: topology,
                                          metadata: try Repository.loadMetadata(db, recordID: recordID),
                                          features: try Repository.loadFeatures(db, recordID: recordID, length: row.int("length")),
                                          notes: try loadNotes(db, recordID: recordID))
        try validateContent(content, length: row.int("length"), dnaChecksum: row.string("sha256"))
        return content
    }

    /// The current-notes projection; absent before schema 4 (including inside the v3 step).
    static func loadNotes(_ db: SQLite, recordID: String) throws -> String? {
        guard try !db.query("SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'record_notes'").isEmpty,
              let row = try db.query("SELECT notes, sha256 FROM record_notes WHERE record_id = ?", [.text(recordID)]).first else { return nil }
        guard Repository.digest(Data(row.string("notes").utf8)) == row.string("sha256") else {
            throw SeqDeckError.message("Record notes checksum failed.")
        }
        return row.string("notes")
    }

    /// Notes are free text with newlines; NUL is refused and an empty value means none.
    static func validNotes(_ notes: String?) -> Bool {
        notes.map { !$0.isEmpty && !$0.unicodeScalars.contains("\0") } ?? true
    }

    static func validateContent(_ content: RecordVersionContent, length: Int, dnaChecksum: String) throws {
        let alphabet = Set("ACGTRYSWKMBDHVN".utf8)
        guard !content.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !content.name.contains("\0"),
              validNotes(content.notes), !content.bases.isEmpty, content.bases.utf8.count == length,
              content.bases.utf8.allSatisfy({ alphabet.contains($0) }),
              Repository.digest(Data(content.bases.utf8)) == dnaChecksum else {
            throw SeqDeckError.message("Integrity check failed for version content or DNA checksum. SeqDeck has not changed the stored data.")
        }
    }

    static func checksum(_ content: RecordVersionContent) throws -> String {
        Repository.digest(Data(try AnnotationCoding.encode(content).utf8))
    }

    static let missingVersion = "Missing or invalid historical version."

    static func load(_ db: SQLite, versionID: String) throws -> RecordVersion {
        guard let row = try db.query("SELECT * FROM record_versions WHERE id = ?", [.text(versionID)]).first,
              UUID(uuidString: row.string("id")) != nil, UUID(uuidString: row.string("record_id")) != nil,
              let kind = RecordVersionKind(rawValue: row.string("kind")),
              let topology = Topology(rawValue: row.string("topology")),
              ISO8601DateFormatter().date(from: row.string("created_at")) != nil else {
            throw SeqDeckError.message(missingVersion)
        }
        var metadata: RecordMetadata?
        if let json = row.optionalString("metadata_json") {
            guard Repository.digest(Data(json.utf8)) == row.optionalString("metadata_sha256") else {
                throw SeqDeckError.message("Historical metadata checksum failed.")
            }
            metadata = try AnnotationCoding.decode(RecordMetadata.self, json)
        } else if row.optionalString("metadata_sha256") != nil {
            throw SeqDeckError.message("Invalid historical metadata checksum.")
        }
        let rows = try db.query("""
            SELECT feature_id AS id, ordinal, label, search_names, feature_json, sha256
            FROM version_features WHERE version_id = ? ORDER BY ordinal
            """, [.text(versionID)])
        let content = RecordVersionContent(name: row.string("name"), originalHeader: row.string("original_header"),
                                          bases: row.string("bases"), topology: topology, metadata: metadata,
                                          features: try Repository.decodeFeatures(rows, length: row.int("length")),
                                          notes: row.optionalString("notes"))
        try validateContent(content, length: row.int("length"), dnaChecksum: row.string("sha256"))
        guard try checksum(content) == row.string("content_sha256") else {
            throw SeqDeckError.message("Historical content checksum failed.")
        }
        return RecordVersion(id: versionID, recordID: row.string("record_id"), number: row.int("number"),
                             predecessorID: row.optionalString("predecessor_id"), originVersionID: row.optionalString("origin_version_id"),
                             createdAt: row.string("created_at"), kind: kind, sha256: row.string("sha256"),
                             contentSHA256: row.string("content_sha256"), content: content)
    }

    /// Caller holds a transaction. Deferred feature and operation FKs permit inserting children
    /// before the version row seals them against all later inserts/updates/deletes. `id` is a
    /// new UUID unless a copied history (bundle import, selective restore) assigned one.
    static func insert(_ db: SQLite, id: String = UUID().uuidString, recordID: String, number: Int, predecessorID: String?, originVersionID: String?,
                       kind: RecordVersionKind, createdAt: String, content: RecordVersionContent,
                       operation: VersionOperation? = nil) throws -> RecordVersion {
        if let operation {
            guard operation.kind == kind else { throw SeqDeckError.message("The operation record does not match its version.") }
            let json = try operation.encoded()
            try db.execute("INSERT INTO version_operations VALUES (?, ?, ?)", [.text(id), .text(json), .text(Repository.digest(Data(json.utf8)))])
        }
        for feature in content.features {
            let json = try AnnotationCoding.encode(feature)
            try db.execute("INSERT INTO version_features VALUES (?, ?, ?, ?, ?, ?, ?)",
                           [.text(id), .text(feature.id), .integer(feature.ordinal), .text(feature.label),
                            .text(feature.searchNames), .text(json), .text(Repository.digest(Data(json.utf8)))])
        }
        let metadataJSON = try content.metadata.map { try AnnotationCoding.encode($0) }
        // The notes column exists from schema 4; the v3 backfill never has notes.
        let notesColumn = content.notes == nil ? "" : ", notes"
        try db.execute("""
            INSERT INTO record_versions(id, record_id, number, predecessor_id, origin_version_id, created_at, kind,
                name, original_header, bases, length, sha256, topology, metadata_json, metadata_sha256, content_sha256\(notesColumn))
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?\(content.notes == nil ? "" : ", ?"))
            """, [.text(id), .text(recordID), .integer(number), predecessorID.map(SQLValue.text) ?? .null,
                   originVersionID.map(SQLValue.text) ?? .null, .text(createdAt), .text(kind.rawValue), .text(content.name),
                   .text(content.originalHeader), .text(content.bases), .integer(content.bases.utf8.count),
                   .text(Repository.digest(Data(content.bases.utf8))), .text(content.topology.rawValue),
                   metadataJSON.map(SQLValue.text) ?? .null,
                   metadataJSON.map { .text(Repository.digest(Data($0.utf8))) } ?? .null, .text(try checksum(content))]
                   + (content.notes.map { [SQLValue.text($0)] } ?? []))
        return try load(db, versionID: id)
    }

    /// A verified version of this library, or nil when no version has that ID.
    static func loadIfPresent(_ db: SQLite, versionID: String) throws -> RecordVersion? {
        try db.query("SELECT id FROM record_versions WHERE id = ?", [.text(versionID)]).isEmpty ? nil : try load(db, versionID: versionID)
    }

    static func current(_ db: SQLite, recordID: String) throws -> RecordVersion {
        guard let head = try db.query("SELECT current_version_id FROM record_heads WHERE record_id = ?", [.text(recordID)]).first else {
            throw SeqDeckError.message("Managed record has no current version.")
        }
        let version = try load(db, versionID: head.string("current_version_id"))
        guard version.recordID == recordID,
              try db.query("SELECT id FROM record_versions WHERE record_id = ? ORDER BY number DESC LIMIT 1", [.text(recordID)]).first?.string("id") == version.id,
              try projectedContent(db, recordID: recordID) == version.content else {
            throw SeqDeckError.message("Current version ownership or content projection is inconsistent.")
        }
        return version
    }

    /// Walks one record's history holding at most the predecessor and the version being
    /// checked. From schema 4 each version's operation record and kind invariant are checked
    /// against its predecessor (DNA kinds replay through `DNAReplay`), as are the record's links.
    static func validateHistory(_ db: SQLite, recordID: String, schema: Int = Repository.schemaVersion) throws {
        let current = try current(db, recordID: recordID)
        guard try validateChain(db, recordID: recordID, schema: schema) == current.id else {
            throw SeqDeckError.message("Invalid current version history.")
        }
    }

    /// The history walk of `validateHistory` without the current projection, shared with
    /// full-history `.seqdeck` bundles, whose tables have the same names and columns.
    /// Returns the last version's ID, or nil for a record without versions.
    static func validateChain(_ db: SQLite, recordID: String, schema: Int) throws -> String? {
        let rows = try db.query("SELECT id FROM record_versions WHERE record_id = ? ORDER BY number", [.text(recordID)])
        var predecessor: RecordVersion?
        var seen = Set<String>()
        for (index, row) in rows.enumerated() {
            let version = try load(db, versionID: row.string("id"))
            guard version.recordID == recordID, version.number == index + 1, version.predecessorID == predecessor?.id,
                  version.kind.isInitial == (index == 0),
                  (version.kind == .restore ? version.originVersionID.map { seen.contains($0) } == true : version.originVersionID == nil) else {
                throw SeqDeckError.message("Invalid version ownership, numbering or history.")
            }
            if schema >= 4 { try VersionOperations.validate(db, version: version, predecessor: predecessor) }
            seen.insert(version.id); predecessor = version
        }
        if schema >= 4 { try VersionOperations.validateLinks(db, recordID: recordID) }
        return predecessor?.id
    }
}

extension Repository {
    public func sequenceRecord(id: String) throws -> SequenceRecord {
        try db.readSnapshot {
            let current = try VersionStorage.current(db, recordID: id)
            guard let row = try db.query("SELECT * FROM records WHERE id = ?", [.text(id)]).first else {
                throw SeqDeckError.message("This record no longer exists.")
            }
            return SequenceRecord(id: id, folderID: row.optionalString("folder_id"), importID: row.string("import_id"),
                                  createdAt: row.string("created_at"), deletedAt: row.optionalString("deleted_at"), currentVersionID: current.id)
        }
    }

    /// Lightweight ordered history; payloads are fetched individually by version(id:).
    public func versionIDs(recordID: String) throws -> [String] {
        try db.readSnapshot {
            _ = try VersionStorage.current(db, recordID: recordID)
            return try db.query("SELECT id FROM record_versions WHERE record_id = ? ORDER BY number", [.text(recordID)]).map { $0.string("id") }
        }
    }

    public func version(id: String) throws -> RecordVersion {
        try db.readSnapshot { try VersionStorage.load(db, versionID: id) }
    }

    /// No restoration UI. Restoring appends a complete snapshot, never rewinds history.
    @discardableResult public func restoreVersion(recordID: String, versionID: String, expectedCurrentVersionID: String) throws -> String {
        let id = try db.transaction {
            let current = try checkedCurrentVersion(recordID: recordID, expectedID: expectedCurrentVersionID)
            let source = try VersionStorage.load(db, versionID: versionID)
            guard source.recordID == recordID else { throw SeqDeckError.message("The historical version belongs to another record.") }
            return try commitVersion(current: current, content: source.content, kind: .restore, originVersionID: source.id).id
        }
        discardAnnotationHistory(recordID: recordID)
        return id
    }

    func checkedCurrentVersion(recordID: String, expectedID: String, allowTrashed: Bool = false) throws -> RecordVersion {
        let current = try VersionStorage.current(db, recordID: recordID)
        let deletedAt = try db.query("SELECT deleted_at FROM records WHERE id = ?", [.text(recordID)]).first?.optionalString("deleted_at")
        guard current.id == expectedID,
              allowTrashed || deletedAt == nil else {
            throw SeqDeckError.message("This edit is stale or the record is in Trash. Reopen it; no changes were saved.")
        }
        return current
    }

    /// Caller holds BEGIN IMMEDIATE. Publish head and projection together with the
    /// immutable snapshot; any insert, projection or validation failure rolls back.
    func commitVersion(current: RecordVersion, content: RecordVersionContent, kind: RecordVersionKind,
                       originVersionID: String? = nil, operation: VersionOperation? = nil) throws -> RecordVersion {
        let version = try VersionStorage.insert(db, recordID: current.recordID, number: current.number + 1,
                                                predecessorID: current.id, originVersionID: originVersionID,
                                                kind: kind, createdAt: Self.now(), content: content, operation: operation)
        // The same invariant validation applies when the library is next opened, so a
        // version that validation would refuse is never committed.
        try VersionOperations.validate(db, version: version, predecessor: current)
        try db.execute("UPDATE records SET name = ?, original_header = ?, bases = ?, length = ?, sha256 = ?, topology = ? WHERE id = ?",
                       [.text(content.name), .text(content.originalHeader), .text(content.bases), .integer(content.bases.utf8.count),
                        .text(version.sha256), .text(content.topology.rawValue), .text(current.recordID)])
        // Avoid rewriting unchanged metadata/features (including their stored checksums).
        if content.metadata != current.content.metadata {
            try db.execute("DELETE FROM record_metadata WHERE record_id = ?", [.text(current.recordID)])
            if let metadata = content.metadata {
                let json = try AnnotationCoding.encode(metadata)
                try db.execute("INSERT INTO record_metadata VALUES (?, ?, ?)",
                               [.text(current.recordID), .text(json), .text(Self.digest(Data(json.utf8)))])
            }
        }
        if content.features != current.content.features {
            try db.execute("DELETE FROM features WHERE record_id = ?", [.text(current.recordID)])
            for feature in content.features {
                let json = try AnnotationCoding.encode(feature)
                try db.execute("INSERT INTO features VALUES (?, ?, ?, ?, ?, ?, ?)",
                               [.text(feature.id), .text(current.recordID), .integer(feature.ordinal), .text(feature.label),
                                .text(feature.searchNames), .text(json), .text(Self.digest(Data(json.utf8)))])
            }
        }
        if content.notes != current.content.notes { try writeNotesProjection(recordID: current.recordID, notes: content.notes) }
        try db.execute("UPDATE record_heads SET current_version_id = ? WHERE record_id = ? AND current_version_id = ?",
                       [.text(version.id), .text(current.recordID), .text(current.id)])
        guard try VersionStorage.current(db, recordID: current.recordID).id == version.id else {
            throw SeqDeckError.message("The current version changed; no changes were saved.")
        }
        return version
    }

    /// The `record_notes` row exists exactly when the head has notes.
    func writeNotesProjection(recordID: String, notes: String?) throws {
        try db.execute("DELETE FROM record_notes WHERE record_id = ?", [.text(recordID)])
        if let notes {
            try db.execute("INSERT INTO record_notes VALUES (?, ?, ?)", [.text(recordID), .text(notes), .text(Self.digest(Data(notes.utf8)))])
        }
    }
}
