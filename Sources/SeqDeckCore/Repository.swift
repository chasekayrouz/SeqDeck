import Foundation
import CryptoKit

/// Sole owner of its SQLite connection. UI and future workspaces share this API,
/// never SQL. Methods execute serially off the main actor.
public actor Repository {
    var annotationEpoch=UUID()
    var annotationRevisions=[String:Int]()
    var contentHistories=[String:ContentHistory]()
    var annotationDataVersion:Int?
    let db: SQLite
    public nonisolated let databaseURL: URL
    public nonisolated let backupDirectory: URL
    public static let schemaVersion = 4

    public init(url: URL, backupDirectory: URL? = nil) throws {
        databaseURL = url.standardizedFileURL
        self.backupDirectory = backupDirectory ?? url.deletingLastPathComponent().appendingPathComponent("Backups", isDirectory: true)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let existed = FileManager.default.fileExists(atPath: url.path)
        // A link whose destination can't be found: SQLite could create the destination and use that folder's sidecars.
        if !existed, let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) {
            throw SeqDeckError.message("The repository file at \(url.path) is a symbolic link to \(destination), which is missing or can't be reached. No library was opened or created; check where the link leads and its permissions.")
        }
        // SQLite follows a symbolic link to the database and uses the target's sidecars.
        let target = url.resolvingSymlinksInPath()
        // Sidecars without their database belong to a library that was moved or deleted. Creating
        // the database would make SQLite delete that WAL and every change not yet checkpointed.
        // A zero-length database file counts as missing: opening it would do the same.
        if !existed || Self.fileSize(target) == 0,
           let sidecar = ["-wal", "-shm"].first(where: { suffix in
               [url, target].contains { FileManager.default.fileExists(atPath: $0.path + suffix) } }) {
            throw SeqDeckError.message("The repository file is missing or empty at \(url.path), but its \(sidecar) file remains. No library was created and nothing was changed; restore the repository file or choose a SeqDeck backup.")
        }
        if existed {
            let probe = try SQLite.probe(path: url.path)
            let applicationID = try probe.query("PRAGMA application_id").first?.int("application_id") ?? 0
            let hasBundleManifest = try !probe.query("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'bundle_info'").isEmpty
            guard applicationID != ShareBundle.applicationID, !hasBundleManifest else { throw ShareBundle.notARepository }
            let version = try probe.query("PRAGMA user_version").first?.int("user_version") ?? 0
            // SeqDeck creates a library in rollback mode and switches to WAL only after its schema
            // exists. A WAL-mode file that is still unversioned kept its content in a `-wal` that is
            // now gone (older builds switched first); initializing it would reset that library.
            if version == 0, Self.headerIsWAL(target) {
                throw SeqDeckError.message("The repository file at \(url.path) is a write-ahead-log library whose -wal file, which held its content, is missing. The database file was not changed; restore the -wal file beside it or choose a SeqDeck backup.")
            }
            guard applicationID == (version >= 4 ? RepositorySchema.applicationID : 0) else {
                throw SeqDeckError.message("This file is not a SeqDeck repository (application ID \(applicationID)). It was not changed.")
            }
            if version == Self.schemaVersion { try RepositorySnapshots.validate(probe) }
            else if version > Self.schemaVersion {
                throw SeqDeckError.message("This repository was created by a newer SeqDeck. Update SeqDeck to open it; no data was reset.")
            }
        }
        // WAL conversion writes the database header. Keep the migration backup gate ahead of it.
        let connection = try SQLite(path: url.path, mode: .snapshot)
        let version = try connection.query("PRAGMA user_version").first?.int("user_version") ?? 0
        guard version <= Self.schemaVersion else {
            throw SeqDeckError.message("This repository was created by a newer SeqDeck. Update SeqDeck to open it; no data was reset.")
        }
        try Migrations.apply(connection, current: version, target: Self.schemaVersion,
                             backupDirectory: self.backupDirectory, steps: RepositorySchema.migrations)
        try connection.execute("PRAGMA journal_mode = WAL")
        // The linked SQLite creates the WAL sidecars on the first read after the switch. Without
        // them a process ending now would leave a WAL-mode file that a read-only probe cannot open.
        _ = try connection.query("SELECT count(*) FROM sqlite_master")
        db = connection
    }

    static func fileSize(_ url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
    }

    /// Bytes 18 and 19 of an SQLite header are the file format versions: 2 means WAL mode.
    static func headerIsWAL(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 20), header.count == 20 else { return false }
        return header[header.startIndex + 18] == 2 || header[header.startIndex + 19] == 2
    }

    public func folders() throws -> [Folder] {
        try db.query("SELECT * FROM folders ORDER BY name COLLATE NOCASE, id").map {
            Folder(id: $0.string("id"), parentID: $0.optionalString("parent_id"), name: $0.string("name"))
        }
    }

    @discardableResult public func createFolder(name: String, parentID: String?) throws -> String {
        let name = try Self.validName(name)
        let id = UUID().uuidString
        try db.execute("INSERT INTO folders(id, parent_id, name, created_at) VALUES (?, ?, ?, ?)", [.text(id), parentID.map(SQLValue.text) ?? .null, .text(name), .text(Self.now())])
        return id
    }

    /// The entire selection of files is parsed before any database mutation.
    /// Any parse or database failure rolls back the entire batch.
    @discardableResult public func importFASTA(urls: [URL], folderID: String?) throws -> [String] {
        try importSequences(urls: urls, folderID: folderID)
    }

    /// `declaredTopology` is an explicit topology for FASTA files, which establish none;
    /// GenBank and SnapGene files keep their own. Scratchpad imports have no folder.
    @discardableResult public func importSequences(urls: [URL], folderID: String?, declaredTopology: Topology? = nil, scratch: Bool = false) throws -> [String] {
        guard !urls.isEmpty else { return [] }
        return try insertImports(urls.map(ParsedImportFile.read), folderID: folderID, skipping: [], declaredTopology: declaredTopology, scratch: scratch)
    }

    /// One transaction for the whole batch. A file whose sequences are all skipped stores nothing;
    /// otherwise its exact bytes are retained once, even when some of its sequences are skipped.
    /// `declaredTopologies` overrides `declaredTopology` per sequence; `.unknown` declares none.
    func insertImports(_ files: [ParsedImportFile?], folderID: String?, skipping: Set<ImportItemID>, declaredTopology: Topology? = nil,
                       declaredTopologies: [ImportItemID: Topology] = [:], scratch: Bool = false, source: ImportOrigin.Source = .file) throws -> [String] {
        let declared = declaredTopology == .unknown ? nil : declaredTopology
        guard !scratch || folderID == nil else { throw SeqDeckError.message("Scratchpad records are not in a folder. Nothing was imported.") }
        return try db.transaction {
            try requireFolder(folderID)
            var ids: [String] = []
            let timestamp = Self.now()
            for case let (fileIndex, file?) in files.enumerated() {
                let selected = file.sequences.indices.filter { !skipping.contains(ImportItemID(file: fileIndex, sequence: $0)) }
                guard !selected.isEmpty else { continue }
                let importID = UUID().uuidString
                try db.execute("INSERT INTO imports VALUES (?, ?, ?, ?, ?)", [.text(importID), .text(file.filename), .blob(file.bytes), .text(Self.digest(file.bytes)), .text(timestamp)])
                for index in selected {
                    let sequence = file.sequences[index]
                    let chosen = declaredTopologies[ImportItemID(file: fileIndex, sequence: index)].map { $0 == .unknown ? nil : $0 } ?? declared
                    // Only FASTA and raw text take a declared topology; they establish none of their own.
                    let applies = chosen != nil && file.format == .fasta
                    let origin = applies || source == .pastedText ? ImportOrigin(source: source, declaredTopology: applies ? chosen : nil) : nil
                    let content = RecordVersionContent(name: sequence.name, originalHeader: sequence.header, bases: sequence.bases,
                                                       topology: applies ? chosen! : sequence.topology, metadata: sequence.metadata,
                                                       features: sequence.features, notes: nil)
                    let id = UUID().uuidString
                    _ = try insertRecord(id: id, importID: importID, folderID: folderID, createdAt: timestamp, content: content,
                                         kind: .imported, operation: origin.map(VersionOperation.imported), scratch: scratch)
                    ids.append(id)
                }
            }
            return ids
        }
    }

    /// Caller holds BEGIN IMMEDIATE. Writes a new record's projection, version 1, head, origin
    /// link and Scratchpad membership, then checks them exactly as validation will.
    func insertRecord(id: String, importID: String, folderID: String?, createdAt: String, content: RecordVersionContent,
                      kind: RecordVersionKind, operation: VersionOperation?, link: RecordLink.Draft? = nil, scratch: Bool) throws -> RecordVersion {
        try db.execute("""
            INSERT INTO records(id, folder_id, import_id, name, original_header, bases, length, sha256, created_at, topology)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [.text(id), folderID.map(SQLValue.text) ?? .null, .text(importID), .text(content.name), .text(content.originalHeader), .text(content.bases),
                  .integer(content.bases.utf8.count), .text(Self.digest(Data(content.bases.utf8))), .text(createdAt), .text(content.topology.rawValue)])
        try insertProjection(recordID: id, content: content)
        let version = try VersionStorage.insert(db, recordID: id, number: 1, predecessorID: nil, originVersionID: nil,
                                                kind: kind, createdAt: createdAt, content: content, operation: operation)
        try db.execute("INSERT INTO record_heads VALUES (?, ?)", [.text(id), .text(version.id)])
        if let link {
            try db.execute("INSERT INTO record_links VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                           [.text(UUID().uuidString), .text(id), .text(version.id), .text(link.kind.rawValue), link.sourceLibraryID.map(SQLValue.text) ?? .null,
                            .text(link.sourceRecordID), .text(link.sourceVersionID), .text(link.sourceContentSHA256),
                            link.sourceFileSHA256.map(SQLValue.text) ?? .null, .text(createdAt)])
        }
        if scratch { try db.execute("INSERT INTO scratch_records VALUES (?, ?)", [.text(id), .text(createdAt)]) }
        _ = try VersionStorage.current(db, recordID: id)
        try VersionOperations.validate(db, version: version, predecessor: nil)
        try VersionOperations.validateLinks(db, recordID: id)
        return version
    }

    /// A new record's metadata, feature and notes projections of `content`.
    func insertProjection(recordID id: String, content: RecordVersionContent) throws {
        if let metadata = content.metadata {
            let json = try AnnotationCoding.encode(metadata)
            try db.execute("INSERT INTO record_metadata VALUES (?, ?, ?)", [.text(id), .text(json), .text(Self.digest(Data(json.utf8)))])
        }
        for feature in content.features {
            let json = try AnnotationCoding.encode(feature)
            try db.execute("INSERT INTO features VALUES (?, ?, ?, ?, ?, ?, ?)", [.text(feature.id), .text(id), .integer(feature.ordinal), .text(feature.label), .text(feature.searchNames), .text(json), .text(Self.digest(Data(json.utf8)))])
        }
        if content.notes != nil { try writeNotesProjection(recordID: id, notes: content.notes) }
    }

    /// Literal, case-insensitive substring search over name/header, source file and
    /// full folder path. Does not fetch nucleotide payloads or source blobs.
    public func records(folderID: String? = nil, trash: Bool = false, search: String = "", rootOnly: Bool = false) throws -> [RecordSummary] {
        try records(matching: LibraryQuery(folderID: folderID, rootOnly: rootOnly, trash: trash, text: search))
    }

    /// Library listing with optional structured filters. `allText` extends the literal
    /// text search to feature qualifier values and record definitions.
    public func records(matching query: LibraryQuery) throws -> [RecordSummary] {
        var sql = Self.summarySQL + " WHERE r.deleted_at IS \(query.trash ? "NOT NULL" : "NULL")"
        var values: [SQLValue] = []
        switch query.scratchpad {
        case .standard where !query.trash: sql += " AND s.record_id IS NULL"
        case .only: sql += " AND s.record_id IS NOT NULL"
        default: break
        }
        if query.rootOnly && !query.includeSubfolders { sql += " AND r.folder_id IS NULL" }
        if let folderID = query.folderID {
            if query.includeSubfolders {
                sql += " AND r.folder_id IN (WITH RECURSIVE nested(id) AS (SELECT ? UNION ALL SELECT f.id FROM folders f JOIN nested n ON f.parent_id = n.id) SELECT id FROM nested)"
            } else { sql += " AND r.folder_id = ?" }
            values.append(.text(folderID))
        }
        let search = query.text
        if !search.isEmpty {
            var clauses = "instr(lower(r.name), lower(?)) > 0 OR instr(lower(r.original_header), lower(?)) > 0 OR instr(lower(i.filename), lower(?)) > 0 OR instr(lower(CASE WHEN s.record_id IS NOT NULL THEN 'Scratchpad' ELSE coalesce(f.path,'Repository root') END), lower(?)) > 0 OR r.id IN (SELECT a.record_id FROM features a WHERE instr(lower(a.search_names), lower(?)) > 0)"
            values += Array(repeating: .text(search), count: 5)
            if query.allText {
                clauses += " OR (json_valid(m.metadata_json) AND instr(lower(coalesce(json_extract(m.metadata_json, '$.definition'), '')), lower(?)) > 0)"
                clauses += " OR r.id IN (SELECT n.record_id FROM record_notes n WHERE instr(lower(n.notes), lower(?)) > 0)"
                values += [.text(search), .text(search)]
                // A raw-JSON prefilter is exact only when the text needs no JSON escaping.
                let escapes = search.unicodeScalars.contains { $0 == "\"" || $0 == "\\" || $0 == "/" || $0.value < 32 }
                clauses += " OR r.id IN (SELECT a.record_id FROM features a, json_each(CASE WHEN json_valid(a.feature_json) THEN a.feature_json ELSE '{}' END, '$.qualifiers') q WHERE \(escapes ? "" : "instr(lower(a.feature_json), lower(?)) > 0 AND ")instr(lower(coalesce(json_extract(q.value, '$.value'), '')), lower(?)) > 0)"
                if !escapes { values.append(.text(search)) }
                values.append(.text(search))
            }
            sql += " AND (\(clauses))"
        }
        if let topology = query.topology { sql += " AND r.topology = ?"; values.append(.text(topology.rawValue)) }
        if let minimum = query.minimumLength { sql += " AND r.length >= ?"; values.append(.integer(minimum)) }
        if let maximum = query.maximumLength { sql += " AND r.length <= ?"; values.append(.integer(maximum)) }
        if let type = query.featureType, !type.isEmpty {
            sql += " AND r.id IN (SELECT a.record_id FROM features a WHERE json_valid(a.feature_json) AND json_extract(a.feature_json, '$.type') = ?)"
            values.append(.text(type))
        }
        if let ids = query.ids {
            sql += " AND r.id IN (SELECT value FROM json_each(?))"
            values.append(.text(try AnnotationCoding.encode(ids.sorted())))
        }
        sql += " ORDER BY r.name COLLATE NOCASE, r.id"
        var result = try db.query(sql, values, cancellable: true).map(Self.summary)
        if let since = query.modifiedSince {
            let parser = ISO8601DateFormatter()
            result = result.filter { parser.date(from: $0.modifiedAt).map { $0 >= since } ?? false }
        }
        return result
    }

    /// Feature types present on live records, for the type filter.
    public func featureTypes() throws -> [String] {
        try db.query("SELECT DISTINCT json_extract(a.feature_json, '$.type') AS type FROM features a JOIN records r ON r.id = a.record_id WHERE r.deleted_at IS NULL AND json_valid(a.feature_json) ORDER BY type COLLATE NOCASE")
            .map { $0.string("type") }.filter { !$0.isEmpty }
    }

    public func record(id: String) throws -> DNARecord {
        try db.readSnapshot {
            guard let row = try db.query(Self.summarySQL + " WHERE r.id = ?", [.text(id)]).first else {
                throw SeqDeckError.message("This record no longer exists.")
            }
            let current = try VersionStorage.current(db, recordID: id)
            let content = current.content
            return DNARecord(summary: Self.summary(row), bases: content.bases, originalHeader: content.originalHeader,
                             sha256: current.sha256, topology: content.topology, metadata: content.metadata, features: content.features,
                             notes: content.notes)
        }
    }

    static func loadMetadata(_ db: SQLite, recordID: String) throws -> RecordMetadata? {
        guard let row = try db.query("SELECT * FROM record_metadata WHERE record_id = ?", [.text(recordID)]).first else { return nil }
        guard Self.digest(Data(row.string("metadata_json").utf8)) == row.string("sha256") else { throw SeqDeckError.message("Record metadata checksum failed.") }
        return try AnnotationCoding.decode(RecordMetadata.self, row.string("metadata_json"))
    }

    static func loadFeatures(_ db: SQLite, recordID: String, length: Int) throws -> [SequenceFeature] {
        try decodeFeatures(db.query("SELECT * FROM features WHERE record_id = ? ORDER BY ordinal", [.text(recordID)]), length: length)
    }

    static func decodeFeatures(_ rows: [[String: SQLValue]], length: Int) throws -> [SequenceFeature] {
        try rows.enumerated().map { index, row in
            guard Self.digest(Data(row.string("feature_json").utf8)) == row.string("sha256") else { throw SeqDeckError.message("Annotation checksum failed.") }
            let feature = try AnnotationCoding.decode(SequenceFeature.self, row.string("feature_json"))
            guard UUID(uuidString: feature.id) != nil, feature.id == row.string("id"), feature.ordinal == index,
                  feature.ordinal == row.int("ordinal"), feature.label == row.string("label"), feature.searchNames == row.string("search_names"), !feature.type.isEmpty,
                  feature.location == (try LocationParser.parse(feature.rawLocation, length: length)) else {
                throw SeqDeckError.message("Invalid annotation identity, ordering or location in repository.")
            }
            try feature.location.validate(length: length)
            return feature
        }
    }

    public func setTrashed(ids: [String], trashed: Bool) throws {
        try db.transaction {
            for id in ids {
                guard try !db.query("SELECT id FROM records WHERE id = ?", [.text(id)]).isEmpty else {
                    throw SeqDeckError.message("A selected record no longer exists. No records were changed.")
                }
                try db.execute("UPDATE records SET deleted_at = ? WHERE id = ?", [trashed ? .text(Self.now()) : .null, .text(id)])
            }
        }
        for id in ids {discardAnnotationHistory(recordID:id)}
    }

    public func integrityCheck() throws -> String {
        try db.query("PRAGMA integrity_check").first?.string("integrity_check") ?? "No result"
    }

    static let summarySQL = """
        WITH RECURSIVE folder_paths(id, path) AS (
            SELECT id, name FROM folders WHERE parent_id IS NULL
            UNION ALL
            SELECT f.id, p.path || ' / ' || f.name FROM folders f JOIN folder_paths p ON f.parent_id = p.id
        )
        SELECT r.id, r.folder_id, r.name, r.length, r.created_at, r.deleted_at, r.topology, i.filename, h.current_version_id,
               CASE WHEN s.record_id IS NOT NULL THEN 'Scratchpad' ELSE coalesce(f.path, 'Repository root') END AS folder_path, s.record_id IS NOT NULL AS scratch,
               CASE WHEN v.kind = 'migration' THEN r.created_at ELSE coalesce(v.created_at, r.created_at) END AS modified_at,
               (SELECT count(*) FROM features a WHERE a.record_id = r.id) AS feature_count,
               CASE WHEN json_valid(m.metadata_json) THEN coalesce(json_extract(m.metadata_json, '$.definition'), '') ELSE '' END AS definition
        FROM records r JOIN imports i ON i.id = r.import_id LEFT JOIN folder_paths f ON f.id = r.folder_id LEFT JOIN record_heads h ON h.record_id = r.id
        LEFT JOIN record_versions v ON v.id = h.current_version_id LEFT JOIN record_metadata m ON m.record_id = r.id
        LEFT JOIN scratch_records s ON s.record_id = r.id
        """
    static func summary(_ row: [String: SQLValue]) -> RecordSummary {
        RecordSummary(id: row.string("id"), folderID: row.optionalString("folder_id"), name: row.string("name"), folderPath: row.string("folder_path"), length: row.int("length"), sourceName: row.string("filename"), importedAt: row.string("created_at"), deletedAt: row.optionalString("deleted_at"), currentVersionID: row.string("current_version_id"),
                      topology: Topology(rawValue: row.string("topology")) ?? .unknown, featureCount: row.int("feature_count"),
                      modifiedAt: row.string("modified_at"), definition: row.string("definition"), isScratch: row.int("scratch") != 0)
    }
    static func now() -> String { ISO8601DateFormatter().string(from: Date()) }
    static func digest(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }
}
