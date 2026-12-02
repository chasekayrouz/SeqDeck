import Foundation

/// Which versions a `.seqdeck` bundle carries for each record.
public enum BundleHistory: String, Sendable, CaseIterable {
    /// Only the current version (the default).
    case head
    /// The complete history from version 1, with operation records and origin links.
    case full
}

/// Formats 1 and 2 of the `.seqdeck` share bundle use a standalone SQLite
/// file in DELETE journal mode with `application_id` `SDKB` and `user_version` equal to the bundle format,
/// independent of the repository schema. Its history tables have the repository's names and
/// columns, so the repository's content and history validators run on a bundle unchanged.
/// Bundles always import as new records with new identities; they never merge.
enum ShareBundle {
    /// 0x53444B42, "SDKB".
    static let applicationID = 1396984642
    static let format = 2
    static let legacyFormat = 1
    static let producer = "SeqDeck"
    /// Bounds checked before any payload is read.
    static let maximumBytes = 8 << 30, maximumRecords = 100_000, maximumVersions = 2_000_000

    static let sizeLimit = SeqDeckError.message("This bundle exceeds SeqDeck’s size or count limits.")

    static let notARepository = SeqDeckError.message(
        "This file is a .seqdeck share bundle, not a SeqDeck library or backup. Import it as a bundle instead; it was not changed.")

    static let infoKeys: Set<String> = ["format", "created_at", "producer", "source_library_id", "repository_schema", "history"]
    static let versionColumns = (RepositorySchema.v3VersionColumns + ", notes").components(separatedBy: ", ")
    static let featureColumns = ["version_id", "feature_id", "ordinal", "label", "search_names", "feature_json", "sha256"]
    static let operationColumns = ["version_id", "operation_json", "sha256"]
    static let linkColumns = ["id", "record_id", "version_id", "kind", "source_library_id", "source_record_id", "source_version_id",
                              "source_content_sha256", "source_file_sha256", "created_at"]
    static let importColumns = ["id", "filename", "original_bytes", "sha256", "imported_at"]

    /// Version-specific DDL, also used to construct the exact schema for validation.
    /// `record_versions` keeps the schema 4 columns and CHECKs without the predecessor and
    /// origin foreign keys, because a `head` bundle omits earlier versions.
    static func create(_ db: SQLite, format: Int) throws {
        try db.execute("CREATE TABLE bundle_info (key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL)")
        try db.execute("""
            CREATE TABLE imports (
                id TEXT PRIMARY KEY NOT NULL,
                filename TEXT NOT NULL,
                original_bytes BLOB NOT NULL,
                sha256 TEXT NOT NULL,
                imported_at TEXT NOT NULL
            )
            """)
        if format == Self.format {
            try db.execute("""
                CREATE TABLE bundle_folders (
                    id TEXT PRIMARY KEY NOT NULL,
                    parent_id TEXT REFERENCES bundle_folders(id),
                    name TEXT NOT NULL
                )
                """)
        }
        let folderColumn = format == Self.format ? "folder_id TEXT REFERENCES bundle_folders(id)" : "folder_path_json TEXT NOT NULL"
        try db.execute("""
            CREATE TABLE bundle_records (
                id TEXT PRIMARY KEY NOT NULL,
                import_id TEXT NOT NULL REFERENCES imports(id),
                created_at TEXT NOT NULL,
                \(folderColumn),
                scratch INTEGER NOT NULL CHECK(scratch IN (0, 1)),
                head_version_id TEXT NOT NULL
            )
            """)
        try db.execute("""
            CREATE TABLE record_versions (
                id TEXT PRIMARY KEY NOT NULL,
                record_id TEXT NOT NULL REFERENCES bundle_records(id),
                number INTEGER NOT NULL CHECK(number > 0),
                predecessor_id TEXT,
                origin_version_id TEXT,
                created_at TEXT NOT NULL,
                kind TEXT NOT NULL CHECK(kind IN (
                    'migration','import','duplicate','bundle_import',
                    'rename','annotation','undo','redo','restore','notes',
                    'set_origin','reverse_complement','set_topology','dna_edit','paste','accept_changes')),
                name TEXT NOT NULL CHECK(length(trim(name)) > 0),
                original_header TEXT NOT NULL,
                bases TEXT NOT NULL CHECK(length(bases) > 0 AND bases NOT GLOB '*[^ACGTRYSWKMBDHVN]*'),
                length INTEGER NOT NULL CHECK(length = length(bases)),
                sha256 TEXT NOT NULL,
                topology TEXT NOT NULL CHECK(topology IN ('unknown','linear','circular')),
                metadata_json TEXT,
                metadata_sha256 TEXT,
                content_sha256 TEXT NOT NULL,
                notes TEXT CHECK(notes IS NULL OR length(notes) > 0),
                UNIQUE(record_id, id),
                UNIQUE(record_id, number),
                CHECK((number = 1 AND predecessor_id IS NULL AND kind IN ('migration','import','duplicate','bundle_import')) OR
                      (number > 1 AND predecessor_id IS NOT NULL AND kind NOT IN ('migration','import','duplicate','bundle_import'))),
                CHECK((kind = 'restore' AND origin_version_id IS NOT NULL) OR
                      (kind != 'restore' AND origin_version_id IS NULL)),
                CHECK((metadata_json IS NULL AND metadata_sha256 IS NULL) OR
                      (metadata_json IS NOT NULL AND metadata_sha256 IS NOT NULL))
            )
            """)
        try db.execute("""
            CREATE TABLE version_features (
                version_id TEXT NOT NULL REFERENCES record_versions(id),
                feature_id TEXT NOT NULL,
                ordinal INTEGER NOT NULL CHECK(ordinal >= 0),
                label TEXT NOT NULL,
                search_names TEXT NOT NULL,
                feature_json TEXT NOT NULL,
                sha256 TEXT NOT NULL,
                PRIMARY KEY(version_id, feature_id),
                UNIQUE(version_id, ordinal)
            )
            """)
        try db.execute("""
            CREATE TABLE version_operations (
                version_id TEXT PRIMARY KEY NOT NULL REFERENCES record_versions(id),
                operation_json TEXT NOT NULL,
                sha256 TEXT NOT NULL
            )
            """)
        try db.execute("""
            CREATE TABLE record_links (
                id TEXT PRIMARY KEY NOT NULL,
                record_id TEXT NOT NULL REFERENCES bundle_records(id),
                version_id TEXT NOT NULL,
                kind TEXT NOT NULL CHECK(kind IN ('duplicate','bundle_import','backup_restore')),
                source_library_id TEXT,
                source_record_id TEXT NOT NULL,
                source_version_id TEXT NOT NULL,
                source_content_sha256 TEXT NOT NULL,
                source_file_sha256 TEXT,
                created_at TEXT NOT NULL,
                FOREIGN KEY(record_id, version_id) REFERENCES record_versions(record_id, id)
            )
            """)
    }

    /// What a validated bundle contains, in bundle order.
    struct Manifest {
        struct Record {
            let id: String
            let importID: String
            let legacyPath: [String]
            let folderID: String?
            let scratch: Bool
            /// The versions it carries, in order: the head alone for a `head` bundle.
            let versionIDs: [String]
        }
        let createdAt: String
        let producer: String
        let sourceLibraryID: String
        let history: BundleHistory
        let folders: BundleFolderGraph?
        let records: [Record]
    }

    /// Opens `url` read-only and freezes it through the backup API into `staging`, then fully
    /// validates the frozen copy. Returns that copy (read-only), its manifest and the SHA-256 of
    /// exactly the bytes that were frozen. The selected file is never written.
    static func freeze(_ url: URL, in staging: URL) throws -> (db: SQLite, manifest: Manifest, sha256: String) {
        guard url.isFileURL else { throw SeqDeckError.message("Choose a file on this Mac.") }
        try checkSize(url)
        let frozenURL = staging.appendingPathComponent("bundle.seqdeck")
        let (_, sha256) = try RepositorySnapshots.checksummed(url) { source in
            try requireBundleIdentity(source)
            try RepositorySnapshots.requireStandalone(source)
            try checkSize(url)
            let frozen = try SQLite(path: frozenURL.path, mode: .snapshot)
            try source.copyContents(to: frozen)
        }
        try checkSize(frozenURL)
        let db = try SQLite(path: frozenURL.path, mode: .readOnly)
        return (db, try validate(db), sha256)
    }

    static func checkSize(_ url: URL) throws {
        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size <= Int64(maximumBytes) else { throw sizeLimit }
    }

    private static func requireBundleIdentity(_ db: SQLite) throws {
        let applicationID = try db.query("PRAGMA application_id").first?.int("application_id") ?? 0
        // Repository tables identify a library or backup whatever its header claims.
        let repositoryTables = try !db.query("SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('records', 'record_heads')").isEmpty
        guard applicationID == Self.applicationID, !repositoryTables else {
            throw SeqDeckError.message(applicationID == RepositorySchema.applicationID || repositoryTables
                ? "This file is a SeqDeck library or backup, not a .seqdeck share bundle. Nothing was imported."
                : "This file is not a .seqdeck share bundle. Nothing was imported.")
        }
    }

    /// Full validation of a bundle, refusing anything that is not exactly a supported bundle:
    /// header, integrity, references and exact DDL; then bounded counts before payloads; then
    /// every import checksum, every version's content checksums, alphabet and features and, for
    /// `full` bundles, the repository's own history validators (`VersionStorage.validateChain`),
    /// including operation records, DNA replay and origin links.
    static func validate(_ db: SQLite) throws -> Manifest {
        try requireBundleIdentity(db)
        let format = try db.query("PRAGMA user_version").first?.int("user_version") ?? 0
        guard format <= Self.format else {
            throw SeqDeckError.message("This bundle was created by a newer SeqDeck (format \(format)). Update SeqDeck to import it; nothing was imported.")
        }
        let invalid = SeqDeckError.message("This .seqdeck bundle is damaged or incomplete. Nothing was imported.")
        guard format == Self.format || format == legacyFormat else { throw invalid }
        let integrity = try db.query("PRAGMA integrity_check")
        guard integrity.count == 1, integrity[0].string("integrity_check") == "ok", try db.query("PRAGMA foreign_key_check").isEmpty else { throw invalid }
        let expected = try SQLite(path: ":memory:", mode: .snapshot)
        try create(expected, format: format)
        guard try RepositorySnapshots.definitions(db) == RepositorySnapshots.definitions(expected) else {
            throw SeqDeckError.message("This file's schema is not a supported .seqdeck bundle. Nothing was imported.")
        }
        let legacy = format == legacyFormat
        guard try legacy || db.query("""
            SELECT 1 FROM bundle_info WHERE key = 'subtree_root_id'
              AND (typeof(value) != 'text' OR length(CAST(value AS BLOB)) NOT IN (0, 36))
            """).isEmpty else { throw BundleFolderGraph.invalid }
        var info = [String: String]()
        for row in try db.query("SELECT key, value FROM bundle_info") { info[row.string("key")] = row.string("value") }
        let expectedKeys = legacy ? infoKeys : infoKeys.union(["subtree_root_id"])
        guard Set(info.keys) == expectedKeys, info["format"] == String(format), info["repository_schema"] == String(Repository.schemaVersion),
              let history = BundleHistory(rawValue: info["history"]!), let library = info["source_library_id"], UUID(uuidString: library) != nil,
              let createdAt = info["created_at"], VersionOperations.isTimestamp(createdAt), let producer = info["producer"],
              !producer.trimmingCharacters(in: .whitespaces).isEmpty, !producer.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw invalid
        }
        let count = { (table: String) in try db.query("SELECT count(*) AS n FROM \(table)")[0].int("n") }
        let recordCount = try count("bundle_records"), versionCount = try count("record_versions")
        let subtreeRootID = info["subtree_root_id"].flatMap { $0.isEmpty ? nil : $0 }
        guard recordCount <= maximumRecords, versionCount <= maximumVersions else { throw sizeLimit }
        guard recordCount > 0 || subtreeRootID != nil else { throw invalid }
        let folders = legacy ? nil : try validateFolders(db, subtreeRootID: subtreeRootID)
        if let folders, folders.subtreeRootID == nil {
            let locations = try db.query("SELECT DISTINCT folder_id FROM bundle_records WHERE folder_id IS NOT NULL").map { $0.string("folder_id") }
            guard folders.ancestors(of: locations).count == folders.ordered.count else { throw BundleFolderGraph.invalid }
        }
        if history == .head {
            guard versionCount == recordCount, try count("version_operations") == 0, try count("record_links") == 0 else { throw invalid }
        }
        // Every original import is evidence for a record in the bundle and matches its checksum.
        guard try db.query("SELECT id FROM imports WHERE id NOT IN (SELECT import_id FROM bundle_records) LIMIT 1").isEmpty else { throw invalid }
        for row in try db.query("SELECT id FROM imports") {
            let source = try db.query("SELECT original_bytes, sha256 FROM imports WHERE id = ?", [.text(row.string("id"))])[0]
            guard case .blob(let bytes) = source["original_bytes"], Repository.digest(bytes) == source.string("sha256") else {
                throw SeqDeckError.message("An original import in this bundle failed its checksum. Nothing was imported.")
            }
        }
        var records = [Manifest.Record]()
        for row in try db.query("SELECT * FROM bundle_records ORDER BY rowid") {
            let id = row.string("id"), head = row.string("head_version_id")
            guard UUID(uuidString: id) != nil, VersionOperations.isTimestamp(row.string("created_at")) else { throw invalid }
            let scratch = row.int("scratch") == 1
            var path = [String]()
            let folderID = row.optionalString("folder_id")
            if legacy {
                guard let labels = try? AnnotationCoding.decode([String].self, row.string("folder_path_json")),
                      labels.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.contains("\0") }) else { throw invalid }
                path = labels
            } else {
                guard folderID.map({ !scratch && folders?.contains($0) == true }) ?? (subtreeRootID == nil) else {
                    throw BundleFolderGraph.invalid
                }
            }
            let versions = try db.query("SELECT id FROM record_versions WHERE record_id = ? ORDER BY number", [.text(id)]).map { $0.string("id") }
            switch history {
            case .head:
                guard versions == [head] else { throw invalid }
                _ = try VersionStorage.load(db, versionID: head)
            case .full:
                guard try VersionStorage.validateChain(db, recordID: id, schema: Repository.schemaVersion) == head else { throw invalid }
            }
            records.append(Manifest.Record(id: id, importID: row.string("import_id"), legacyPath: path, folderID: folderID, scratch: scratch, versionIDs: versions))
        }
        return Manifest(createdAt: createdAt, producer: producer, sourceLibraryID: library, history: history, folders: folders, records: records)
    }

    private static func validateFolders(_ db: SQLite, subtreeRootID: String?) throws -> BundleFolderGraph {
        let bounds = try db.query("""
            SELECT count(*) AS n, coalesce(sum(length(CAST(name AS BLOB))), 0) AS bytes,
                   coalesce(max(length(CAST(name AS BLOB))), 0) AS max_label,
                   coalesce(max(length(CAST(id AS BLOB))), 0) AS max_id
            FROM bundle_folders
            """)[0]
        guard bounds.int("n") <= BundleFolderGraph.maximumFolders,
              bounds.int("bytes") <= BundleFolderGraph.maximumTotalLabelBytes,
              bounds.int("max_label") <= BundleFolderGraph.maximumLabelBytes, bounds.int("max_id") <= 36 else {
            throw BundleFolderGraph.invalid
        }
        guard try db.query("""
            SELECT 1 FROM bundle_folders
            WHERE typeof(id) != 'text' OR typeof(name) != 'text'
               OR (parent_id IS NOT NULL AND (typeof(parent_id) != 'text' OR length(CAST(parent_id AS BLOB)) != 36))
            LIMIT 1
            """).isEmpty, try db.query("""
            SELECT 1 FROM bundle_records
            WHERE folder_id IS NOT NULL AND (typeof(folder_id) != 'text' OR length(CAST(folder_id AS BLOB)) != 36)
            LIMIT 1
            """).isEmpty else { throw BundleFolderGraph.invalid }
        let folders = try db.query("""
            SELECT CAST(id AS BLOB) AS id, CAST(parent_id AS BLOB) AS parent_id, CAST(name AS BLOB) AS name
            FROM bundle_folders ORDER BY id
            """).map { row -> Folder in
            func decode(_ key: String) throws -> String? {
                if case .null = row[key] { return nil }
                guard case .blob(let bytes) = row[key], let text = String(data: bytes, encoding: .utf8), !text.contains("\0") else {
                    throw BundleFolderGraph.invalid
                }
                return text
            }
            guard let id = try decode("id"), let name = try decode("name") else { throw BundleFolderGraph.invalid }
            return Folder(id: id, parentID: try decode("parent_id"), name: name)
        }
        return try BundleFolderGraph(folders, subtreeRootID: subtreeRootID)
    }
}

/// What a `.seqdeck` bundle would import, from a validated private copy. Nothing is written.
public struct BundlePreview: Sendable {
    public struct Record: Identifiable, Sendable {
        /// The record's ID in the source library. Importing gives it a new one.
        public let id: String
        public let name: String
        public let length: Int
        public let topology: Topology
        public let featureCount: Int
        /// Versions it carries: 1 in a `head` bundle.
        public let versionCount: Int
        public let notes: String?
        /// SHA-256 of the current DNA only, as stored for records.
        public let sha256: String
        /// The original import's filename (its bytes are always included).
        public let sourceFilename: String
        /// Folder identity within this bundle; absent for format 1, root or Scratchpad records.
        public let sourceFolderID: String?
        let folderGraph: BundleFolderGraph?
        let legacyPath: [String]
        public var folderPath: [String] { sourceFolderID.flatMap { folderGraph?.path(to: $0) } ?? legacyPath }

        /// A bounded path for review, with same-named siblings distinguished by ID.
        public var folderDisplayPath: String {
            if let sourceFolderID, let folderGraph { return folderGraph.displayPath(to: sourceFolderID) }
            return String(legacyPath.suffix(4).map { String($0.prefix(80)) }.joined(separator: " / ").prefix(320))
        }
        /// A Scratchpad record in the source library.
        public let isScratch: Bool
        /// Library records with the same DNA: live first, then Trash, each by name.
        public let duplicates: [ImportDuplicate]
        /// A library or Trash record has the same DNA and topology.
        public let isExactDuplicate: Bool
        /// Library records that are this record (the bundle came from this library) or that
        /// were copied from it before (bundle imports, restores, duplicates). Importing again
        /// creates another independent copy; nothing is merged.
        public let relatedRecordIDs: [String]
        /// Pastes in its history whose source record is not in the bundle. Replay still proves
        /// their DNA; the source region cannot be compared.
        public let externalPasteSources: Int
    }
    public let url: URL
    /// SHA-256 of the bundle file as previewed. Importing refuses a file that changed since.
    public let fileSHA256: String
    public let history: BundleHistory
    public let createdAt: String
    public let producer: String
    /// The exporting library's identity (informational).
    public let sourceLibraryID: String
    /// The bundle was exported from this library: importing creates copies beside the originals.
    public let isFromThisLibrary: Bool
    public let records: [Record]
    let folderGraph: BundleFolderGraph?
    public var folderCount: Int { folderGraph?.ordered.count ?? 0 }
    public var subtreeName: String? {
        guard let folderGraph, folderGraph.subtreeRootID != nil else { return nil }
        return folderGraph.ordered.first?.name
    }
    /// Non-fatal findings to show before importing. A bundle that fails validation is refused
    /// with an error instead of a preview.
    public let warnings: [String]
    public var versionCount: Int { records.reduce(0) { $0 + $1.versionCount } }
}

/// A written bundle.
public struct BundleExportResult: Sendable {
    public let url: URL
    public let recordCount: Int
    public let folderCount: Int
    public let versionCount: Int
    /// SHA-256 of the published file.
    public let sha256: String
}

extension Repository {
    /// Writes a `.seqdeck` bundle of the records `recordIDs` (live records only, in this order;
    /// repeated IDs are ignored) to `destination`, a new file outside the library folder, its backups and
    /// `protectedDirectory`. A `head` bundle (the default) carries each current version; `full`
    /// carries every version with its operation record and origin links. Original import bytes
    /// are always included. A full-history paste whose source record is not exported names this
    /// library as its source (`PasteRecord.sourceLibraryID`), so the bundle stays readable.
    /// The bundle is built in private staging beside the destination from one read snapshot,
    /// validated exactly as an importer validates it, then published without overwriting.
    /// The library is not changed.
    @discardableResult
    public func exportBundle(recordIDs: [String], history: BundleHistory = .head, to destination: URL,
                             protecting protectedDirectory: URL) throws -> BundleExportResult {
        var seen = Set<String>()
        let ids = recordIDs.filter { seen.insert($0).inserted }
        guard !ids.isEmpty else { throw SeqDeckError.message("Select at least one record to share.") }
        return try exportBundle(ids: ids, subtree: nil, history: history, to: destination, protecting: protectedDirectory)
    }

    /// Exports a reviewed folder, refusing a changed subtree until it is reviewed again.
    public func exportBundle(subtree: BundleSubtree, history: BundleHistory = .head, to destination: URL,
                             protecting protectedDirectory: URL) throws -> BundleExportResult {
        try exportBundle(ids: subtree.records.map(\.id), subtree: subtree, history: history, to: destination, protecting: protectedDirectory)
    }

    private func exportBundle(ids: [String], subtree: BundleSubtree?, history: BundleHistory, to destination: URL,
                              protecting protectedDirectory: URL) throws -> BundleExportResult {
        guard ids.count <= ShareBundle.maximumRecords else { throw ShareBundle.sizeLimit }
        let destination = destination.standardizedFileURL
        for protected in [protectedDirectory, databaseURL.deletingLastPathComponent(), backupDirectory] {
            try SafeExport.validate(destination, protectedDirectory: protected)
        }
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path) else {
            throw SeqDeckError.message("A file already exists at that destination. Choose a new filename; SeqDeck never overwrites files.")
        }
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".seqdeck-bundle-\(UUID().uuidString)")
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let staged = staging.appendingPathComponent("bundle.seqdeck")
        try db.readSnapshot {
            if let subtree, try bundleSubtree(folderID: subtree.root.id) != subtree {
                throw SeqDeckError.message("The folder contents changed. Reopen the export review and try again.")
            }
            try writeBundle(ids: ids, subtree: subtree, history: history, to: staged)
        }
        try ShareBundle.checkSize(staged)
        let manifest = try ShareBundle.validate(SQLite(path: staged.path, mode: .readOnly))
        guard manifest.records.map(\.id) == ids, manifest.history == history, manifest.folders?.subtreeRootID == subtree?.root.id else {
            throw SeqDeckError.message("The bundle did not validate after writing. Nothing was exported.")
        }
        let sha256 = try RepositorySnapshots.fileSHA256(staged)
        try ShareBundle.publish(staged, to: destination)
        return BundleExportResult(url: destination, recordCount: ids.count, folderCount: manifest.folders?.ordered.count ?? 0,
                                  versionCount: manifest.records.reduce(0) { $0 + $1.versionIDs.count },
                                  sha256: sha256)
    }

    /// Caller holds a read snapshot. Copies stored rows verbatim (content, features, checksums),
    /// so the bundle carries exactly what the library holds; only foreign paste sources change.
    private func writeBundle(ids: [String], subtree: BundleSubtree?, history: BundleHistory, to url: URL) throws {
        let library = try libraryIdentityID()
        var plan = [(row: [String: SQLValue], versions: [String])]()
        var versionCount = 0
        for id in ids {
            guard let row = try db.query("""
                SELECT r.id, r.name, r.import_id, r.folder_id, r.created_at, r.deleted_at,
                       EXISTS(SELECT 1 FROM scratch_records s WHERE s.record_id = r.id) AS scratch
                FROM records r WHERE r.id = ?
                """, [.text(id)]).first else {
                throw SeqDeckError.message("A selected record no longer exists. Nothing was exported.")
            }
            guard row.optionalString("deleted_at") == nil else {
                throw SeqDeckError.message("‘\(row.string("name"))’ is in Trash. Restore it before sharing; nothing was exported.")
            }
            let head = try VersionStorage.current(db, recordID: id)
            let versions = history == .head ? [head.id]
                : try db.query("SELECT id FROM record_versions WHERE record_id = ? ORDER BY number LIMIT ?",
                               [.text(id), .integer(ShareBundle.maximumVersions - versionCount + 1)]).map { $0.string("id") }
            versionCount += versions.count
            guard versionCount <= ShareBundle.maximumVersions else { throw ShareBundle.sizeLimit }
            plan.append((row, versions))
        }
        let folders = try subtree?.folders ?? bundleFolderGraph(locations: plan.compactMap { $0.row.optionalString("folder_id") }).ordered
        let exported = Set(plan.flatMap(\.versions))
        let bundle = try SQLite(path: url.path, mode: .snapshot)
        try bundle.execute("PRAGMA journal_mode = DELETE")
        let pageSize = try bundle.query("PRAGMA page_size")[0].int("page_size")
        try bundle.execute("PRAGMA max_page_count = \(ShareBundle.maximumBytes / pageSize)")
        func copy(_ row: [String: SQLValue], _ columns: [String], into table: String) throws {
            try bundle.execute("INSERT INTO \(table)(\(columns.joined(separator: ", "))) VALUES (\(columns.map { _ in "?" }.joined(separator: ", ")))",
                               columns.map { row[$0] ?? .null })
        }
        try bundle.transaction {
            try ShareBundle.create(bundle, format: ShareBundle.format)
            for (key, value) in [("format", String(ShareBundle.format)), ("created_at", Self.now()), ("producer", ShareBundle.producer),
                                 ("source_library_id", library), ("repository_schema", String(Self.schemaVersion)), ("history", history.rawValue),
                                 ("subtree_root_id", subtree?.root.id ?? "")] {
                try bundle.execute("INSERT INTO bundle_info VALUES (?, ?)", [.text(key), .text(value)])
            }
            for folder in folders {
                try bundle.execute("INSERT INTO bundle_folders VALUES (?, ?, ?)",
                                   [.text(folder.id), folder.parentID.map(SQLValue.text) ?? .null, .text(folder.name)])
            }
            var imports = Set<String>()
            for (row, versions) in plan {
                let id = row.string("id"), importID = row.string("import_id")
                if imports.insert(importID).inserted {
                    try copy(db.query("SELECT * FROM imports WHERE id = ?", [.text(importID)])[0], ShareBundle.importColumns, into: "imports")
                }
                try bundle.execute("INSERT INTO bundle_records VALUES (?, ?, ?, ?, ?, ?)",
                                   [.text(id), .text(importID), .text(row.string("created_at")),
                                    row["folder_id"] ?? .null, .integer(row.int("scratch") == 0 ? 0 : 1),
                                    .text(versions.last!)])
                for versionID in versions {
                    let version = try db.query("SELECT * FROM record_versions WHERE id = ?", [.text(versionID)])[0]
                    try copy(version, ShareBundle.versionColumns, into: "record_versions")
                    for feature in try db.query("SELECT * FROM version_features WHERE version_id = ? ORDER BY ordinal", [.text(versionID)]) {
                        try copy(feature, ShareBundle.featureColumns, into: "version_features")
                    }
                    guard history == .full, var operation = try db.query("SELECT * FROM version_operations WHERE version_id = ?", [.text(versionID)]).first else { continue }
                    if version.string("kind") == RecordVersionKind.paste.rawValue,
                       case .dnaChange(let record)? = try VersionOperations.load(db, versionID: versionID, kind: .paste), let paste = record.paste,
                       paste.sourceLibraryID == nil, !exported.contains(paste.sourceVersionID) {
                        let json = try VersionOperation.dnaChange(record.replacing(paste: paste.foreign(library: library))).encoded()
                        operation["operation_json"] = .text(json); operation["sha256"] = .text(Self.digest(Data(json.utf8)))
                    }
                    try copy(operation, ShareBundle.operationColumns, into: "version_operations")
                }
                if history == .full {
                    for link in try db.query("SELECT * FROM record_links WHERE record_id = ? ORDER BY rowid", [.text(id)]) {
                        try copy(link, ShareBundle.linkColumns, into: "record_links")
                    }
                }
            }
            try bundle.execute("PRAGMA application_id = \(ShareBundle.applicationID)")
            try bundle.execute("PRAGMA user_version = \(ShareBundle.format)")
        }
    }

    /// Validates a `.seqdeck` bundle on a private frozen copy and describes what importing it
    /// would add. Writes nothing to the library or beside the bundle; refuses a damaged,
    /// tampered or newer bundle, and a library or backup file, with an error.
    public func previewBundle(at url: URL) throws -> BundlePreview {
        let staging = try RepositorySnapshots.privateStaging("SeqDeckBundle")
        defer { try? FileManager.default.removeItem(at: staging) }
        let (bundle, manifest, sha256) = try ShareBundle.freeze(url, in: staging)
        let thisLibrary = try libraryIdentityID()
        // One head at a time; only what the preview shows is kept.
        var heads = [(record: ShareBundle.Manifest.Record, name: String, length: Int, topology: Topology, features: Int, notes: String?,
                      sha256: String, filename: String, external: Int)]()
        for record in manifest.records {
            let head = try VersionStorage.load(bundle, versionID: record.versionIDs.last!)
            var external = 0
            for row in try bundle.query("SELECT id FROM record_versions WHERE record_id = ? AND kind = 'paste'", [.text(record.id)]) {
                if case .dnaChange(let change)? = try VersionOperations.load(bundle, versionID: row.string("id"), kind: .paste), let paste = change.paste,
                   try bundle.query("SELECT id FROM record_versions WHERE id = ?", [.text(paste.sourceVersionID)]).isEmpty { external += 1 }
            }
            let filename = try bundle.query("SELECT filename FROM imports WHERE id = ?", [.text(record.importID)])[0].string("filename")
            let content = head.content
            heads.append((record, content.name, content.bases.utf8.count, content.topology, content.features.count, content.notes, head.sha256, filename, external))
        }
        let matches = try db.readSnapshot { try recordsWithDNA(Set(heads.map(\.sha256))) }
        let records = try heads.map { entry -> BundlePreview.Record in
            let duplicates = (matches[entry.sha256] ?? []).map {
                ImportDuplicate(record: $0, match: $0.topology == entry.topology ? .sameDNAAndTopology : .sameDNA)
            }
            let related = try db.query("""
                SELECT id FROM records WHERE id = ? UNION SELECT record_id AS id FROM record_links WHERE source_record_id = ? ORDER BY id
                """, [.text(entry.record.id), .text(entry.record.id)]).map { $0.string("id") }
            return BundlePreview.Record(id: entry.record.id, name: entry.name, length: entry.length, topology: entry.topology,
                                        featureCount: entry.features, versionCount: entry.record.versionIDs.count, notes: entry.notes,
                                        sha256: entry.sha256, sourceFilename: entry.filename, sourceFolderID: entry.record.folderID,
                                        folderGraph: manifest.folders, legacyPath: entry.record.legacyPath,
                                        isScratch: entry.record.scratch, duplicates: duplicates,
                                        isExactDuplicate: duplicates.contains { $0.match == .sameDNAAndTopology },
                                        relatedRecordIDs: related, externalPasteSources: entry.external)
        }
        var warnings = [String]()
        if manifest.folders == nil, manifest.records.contains(where: { !$0.legacyPath.isEmpty }) {
            warnings.append("This older bundle carries folder labels only. The labels are shown for reference and checked records go directly to the destination.")
        }
        if manifest.sourceLibraryID == thisLibrary {
            warnings.append("These records were exported from this library. Importing creates independent copies beside them; nothing is merged.")
        }
        let related = records.filter { !$0.relatedRecordIDs.isEmpty }.count
        if related > 0, manifest.sourceLibraryID != thisLibrary {
            warnings.append("\(related) of these records were imported here before. Importing again creates new, independent copies.")
        }
        let duplicates = records.filter { !$0.duplicates.isEmpty }.count
        if duplicates > 0 { warnings.append("\(duplicates) of these records have the same DNA as records already in this library.") }
        let external = records.reduce(0) { $0 + $1.externalPasteSources }
        if external > 0 {
            warnings.append("\(external) pasted regions came from records that are not in this bundle. Their DNA is verified by replay; their sources cannot be compared.")
        }
        return BundlePreview(url: url, fileSHA256: sha256, history: manifest.history, createdAt: manifest.createdAt, producer: manifest.producer,
                             sourceLibraryID: manifest.sourceLibraryID, isFromThisLibrary: manifest.sourceLibraryID == thisLibrary,
                             records: records, folderGraph: manifest.folders, warnings: warnings)
    }

    /// Imports the previewed bundle's records, except `skipping` (bundle record IDs), as NEW
    /// records in `folderID` (or the Scratchpad with `scratch`), in one transaction. Records,
    /// versions, features, operation records and original imports all get new identities, with
    /// every internal reference remapped; nothing is ever merged into an existing record, so
    /// importing a bundle twice creates two independent copies. Each record starts with a
    /// `bundle_import` version 1 (the bundle's head, or its version 1 for a `full` bundle,
    /// followed by the remaining versions with their numbers, kinds and timestamps) and a
    /// `bundle_import` link naming the source library, record and version and the bundle file.
    /// With folder recreation, a full selection also copies exported empty folders; a
    /// partial selection copies only the ancestors of checked records. A folder-only bundle
    /// can be imported with recreation enabled.
    /// The bundle is frozen and validated again, and must be byte-identical to the preview.
    /// Every imported history passes the repository's validators before COMMIT; any failure rolls
    /// back the whole import. Returns the new record IDs in bundle order.
    @discardableResult
    public func importBundle(_ preview: BundlePreview, folderID: String?, skipping: Set<String> = [], scratch: Bool = false,
                             recreateFolderPaths: Bool = false) throws -> [String] {
        let bundleIDs = preview.records.map(\.id)
        guard skipping.isSubset(of: bundleIDs) else { throw SeqDeckError.message("The import selection does not match the preview. Nothing was imported.") }
        guard !scratch || folderID == nil else { throw SeqDeckError.message("Scratchpad records are not in a folder. Nothing was imported.") }
        guard !recreateFolderPaths || (!scratch && preview.folderGraph != nil) else {
            throw SeqDeckError.message("Folder recreation requires a bundle with folder identities and a library destination.")
        }
        guard skipping.count < bundleIDs.count || (bundleIDs.isEmpty && recreateFolderPaths) else { return [] }
        let staging = try RepositorySnapshots.privateStaging("SeqDeckBundle")
        defer { try? FileManager.default.removeItem(at: staging) }
        let (bundle, manifest, sha256) = try ShareBundle.freeze(preview.url, in: staging)
        guard sha256 == preview.fileSHA256, manifest.records.map(\.id) == bundleIDs else {
            throw SeqDeckError.message("The bundle changed since it was previewed. Preview it again; nothing was imported.")
        }
        let selected = manifest.records.filter { !skipping.contains($0.id) }
        let source = HistoryCopy.Source(db: bundle, kind: .bundle, libraryID: manifest.sourceLibraryID, fileSHA256: sha256,
                                        records: selected.map {
                                            HistoryCopy.Record(id: $0.id, importID: $0.importID, versionIDs: $0.versionIDs)
                                        })
        return try db.transaction {
            try requireFolder(folderID)
            var placements = [String: String]()
            if recreateFolderPaths, let graph = manifest.folders {
                let folders = skipping.isEmpty ? graph.ordered : graph.ancestors(of: selected.compactMap(\.folderID))
                let copied = try recreateBundleFolders(folders, under: folderID)
                for record in selected {
                    if let sourceFolder = record.folderID {
                        guard let destinationFolder = copied[sourceFolder] else { throw BundleFolderGraph.invalid }
                        placements[record.id] = destinationFolder
                    }
                }
            }
            return try copyHistories(source, folderID: folderID, scratch: scratch, folderByRecord: placements)
        }
    }
}

extension ShareBundle {
    /// Moves the closed staged bundle into place without ever replacing an existing file.
    static func publish(_ staged: URL, to destination: URL) throws {
        let exists = SeqDeckError.message("A file already exists at that destination. Choose a new filename; SeqDeck never overwrites files.")
        let result = staged.path.withCString { from in destination.path.withCString { to in renamex_np(from, to, UInt32(RENAME_EXCL)) } }
        guard result != 0 else { return }
        let code = errno
        guard code != EEXIST else { throw exists }
        // Volumes without exclusive rename (some network and FAT volumes) fall back to a checked move.
        guard code == ENOTSUP || code == EINVAL else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw exists }
        try FileManager.default.moveItem(at: staged, to: destination)
    }
}
