import Foundation

/// Released schema definitions are immutable. Add a new migration, never edit v1.
enum RepositorySchema {
    static var migrations: [Int: (SQLite) throws -> Void] {
        [1: createV1, 2: migrateToV2, 3: migrateToV3, 4: { try migrateToV4($0) }]
    }
    /// Steps that rebuild a table and so run inside `Migrations.apply`'s foreign-key window.
    static let foreignKeysOff: Set<Int> = [4]
    /// `PRAGMA application_id` of a repository from schema 4: 0x53444B52, "SDKR". Earlier schemas have 0.
    static let applicationID = 1396984658
    static func createV1(_ connection: SQLite) throws {
                try connection.execute("""
                    CREATE TABLE folders (
                        id TEXT PRIMARY KEY NOT NULL,
                        parent_id TEXT REFERENCES folders(id) ON DELETE RESTRICT,
                        name TEXT NOT NULL CHECK(length(trim(name)) > 0),
                        created_at TEXT NOT NULL
                    )
                    """)
                try connection.execute("CREATE INDEX folders_parent ON folders(parent_id)")
                try connection.execute("""
                    CREATE TABLE imports (
                        id TEXT PRIMARY KEY NOT NULL,
                        filename TEXT NOT NULL,
                        original_bytes BLOB NOT NULL,
                        sha256 TEXT NOT NULL,
                        imported_at TEXT NOT NULL
                    )
                    """)
                try connection.execute("""
                    CREATE TABLE records (
                        id TEXT PRIMARY KEY NOT NULL,
                        folder_id TEXT REFERENCES folders(id) ON DELETE RESTRICT,
                        import_id TEXT NOT NULL REFERENCES imports(id) ON DELETE RESTRICT,
                        name TEXT NOT NULL CHECK(length(trim(name)) > 0),
                        original_header TEXT NOT NULL,
                        bases TEXT NOT NULL CHECK(length(bases) > 0 AND bases NOT GLOB '*[^ACGTRYSWKMBDHVN]*'),
                        length INTEGER NOT NULL CHECK(length = length(bases)),
                        sha256 TEXT NOT NULL,
                        topology TEXT NOT NULL DEFAULT 'unknown' CHECK(topology IN ('unknown','linear','circular')),
                        created_at TEXT NOT NULL,
                        deleted_at TEXT
                    )
                    """)
                try connection.execute("CREATE INDEX records_folder ON records(folder_id, deleted_at, name COLLATE NOCASE)")
                try connection.execute("CREATE INDEX records_name ON records(deleted_at, name COLLATE NOCASE)")
    }
    static func migrateToV2(_ db: SQLite) throws {
        try db.execute("""
            CREATE TABLE record_metadata (
                record_id TEXT PRIMARY KEY NOT NULL REFERENCES records(id) ON DELETE CASCADE,
                metadata_json TEXT NOT NULL,
                sha256 TEXT NOT NULL
            )
            """)
        try db.execute("""
            CREATE TABLE features (
                id TEXT PRIMARY KEY NOT NULL,
                record_id TEXT NOT NULL REFERENCES records(id) ON DELETE CASCADE,
                ordinal INTEGER NOT NULL CHECK(ordinal >= 0),
                label TEXT NOT NULL,
                search_names TEXT NOT NULL,
                feature_json TEXT NOT NULL,
                sha256 TEXT NOT NULL,
                UNIQUE(record_id, ordinal)
            )
            """)
    }

    /// Additive current-content projection: released v1/v2 tables stay unchanged.
    static func createV3(_ db: SQLite) throws {
        try db.execute("""
            CREATE TABLE record_versions (
                id TEXT PRIMARY KEY NOT NULL,
                record_id TEXT NOT NULL REFERENCES records(id) ON DELETE RESTRICT,
                number INTEGER NOT NULL CHECK(number > 0),
                predecessor_id TEXT,
                origin_version_id TEXT,
                created_at TEXT NOT NULL,
                kind TEXT NOT NULL CHECK(kind IN ('migration','import','rename','annotation','undo','redo','restore')),
                name TEXT NOT NULL CHECK(length(trim(name)) > 0),
                original_header TEXT NOT NULL,
                bases TEXT NOT NULL CHECK(length(bases) > 0 AND bases NOT GLOB '*[^ACGTRYSWKMBDHVN]*'),
                length INTEGER NOT NULL CHECK(length = length(bases)),
                sha256 TEXT NOT NULL,
                topology TEXT NOT NULL CHECK(topology IN ('unknown','linear','circular')),
                metadata_json TEXT,
                metadata_sha256 TEXT,
                content_sha256 TEXT NOT NULL,
                UNIQUE(record_id, id),
                UNIQUE(record_id, number),
                FOREIGN KEY(record_id, predecessor_id) REFERENCES record_versions(record_id, id) ON DELETE RESTRICT,
                FOREIGN KEY(record_id, origin_version_id) REFERENCES record_versions(record_id, id) ON DELETE RESTRICT,
                CHECK((number = 1 AND predecessor_id IS NULL AND kind IN ('migration','import')) OR
                      (number > 1 AND predecessor_id IS NOT NULL AND kind NOT IN ('migration','import'))),
                CHECK((kind = 'restore' AND origin_version_id IS NOT NULL) OR
                      (kind != 'restore' AND origin_version_id IS NULL)),
                CHECK((metadata_json IS NULL AND metadata_sha256 IS NULL) OR
                      (metadata_json IS NOT NULL AND metadata_sha256 IS NOT NULL))
            )
            """)
        try db.execute("""
            CREATE TABLE version_features (
                version_id TEXT NOT NULL REFERENCES record_versions(id) ON DELETE RESTRICT DEFERRABLE INITIALLY DEFERRED,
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
            CREATE TABLE record_heads (
                record_id TEXT PRIMARY KEY NOT NULL REFERENCES records(id) ON DELETE RESTRICT,
                current_version_id TEXT NOT NULL,
                FOREIGN KEY(record_id, current_version_id) REFERENCES record_versions(record_id, id) ON DELETE RESTRICT
            )
            """)
        for table in ["record_versions", "version_features"] {
            for operation in ["UPDATE", "DELETE"] {
                try db.execute("""
                    CREATE TRIGGER \(table)_no_\(operation.lowercased()) BEFORE \(operation) ON \(table)
                    BEGIN SELECT RAISE(ABORT, 'Historical versions are immutable'); END
                    """)
            }
        }
        // Features are inserted before their parent version, inside one transaction.
        // Inserting the version seals the snapshot against later feature additions.
        try db.execute("""
            CREATE TRIGGER version_features_sealed BEFORE INSERT ON version_features
            WHEN EXISTS(SELECT 1 FROM record_versions WHERE id = NEW.version_id)
            BEGIN SELECT RAISE(ABORT, 'Historical versions are immutable'); END
            """)
        try db.execute("""
            CREATE TRIGGER record_versions_append BEFORE INSERT ON record_versions
            WHEN EXISTS(SELECT 1 FROM record_versions WHERE id = NEW.id)
              OR NEW.number != coalesce((SELECT max(number) + 1 FROM record_versions WHERE record_id = NEW.record_id), 1)
              OR (NEW.number > 1 AND NEW.predecessor_id IS NOT
                  (SELECT id FROM record_versions WHERE record_id = NEW.record_id ORDER BY number DESC LIMIT 1))
              OR (NEW.origin_version_id IS NOT NULL AND NOT EXISTS
                  (SELECT 1 FROM record_versions WHERE record_id = NEW.record_id AND id = NEW.origin_version_id AND number < NEW.number))
            BEGIN SELECT RAISE(ABORT, 'Versions must append to their own history'); END
            """)
        for operation in ["INSERT", "UPDATE"] {
            try db.execute("""
                CREATE TRIGGER record_heads_latest_\(operation.lowercased()) BEFORE \(operation) ON record_heads
                WHEN NEW.current_version_id IS NOT
                    (SELECT id FROM record_versions WHERE record_id = NEW.record_id ORDER BY number DESC LIMIT 1)
                BEGIN SELECT RAISE(ABORT, 'Current version must be the latest owned version'); END
                """)
        }
        try db.execute("""
            CREATE TRIGGER record_heads_no_delete BEFORE DELETE ON record_heads
            BEGIN SELECT RAISE(ABORT, 'Managed records must retain a current version'); END
            """)
        try db.execute("""
            CREATE TRIGGER record_heads_identity BEFORE UPDATE OF record_id ON record_heads
            WHEN OLD.record_id != NEW.record_id
            BEGIN SELECT RAISE(ABORT, 'Record identity is immutable'); END
            """)
    }

    static func migrateToV3(_ db: SQLite) throws {
        try createV3(db)
        let timestamp = Repository.now()
        for row in try db.query("SELECT id FROM records ORDER BY id") {
            let recordID = row.string("id")
            let content = try VersionStorage.projectedContent(db, recordID: recordID)
            let version = try VersionStorage.insert(db, recordID: recordID, number: 1, predecessorID: nil,
                                                    originVersionID: nil, kind: .migration, createdAt: timestamp, content: content)
            try db.execute("INSERT INTO record_heads VALUES (?, ?)", [.text(recordID), .text(version.id)])
        }
    }

    /// Stages of the v4 step at which tests inject failures.
    enum V4Stage { case copied, renamed, created }

    /// The v4 step: rebuild `record_versions` with the widened kind CHECK and `notes`, add the
    /// schema 4 tables, then record this library's identity and application ID. The caller
    /// (`Migrations.apply`) holds the transaction with foreign keys off. No history is
    /// invented: v3 versions keep their rows, have no operation records and NULL notes.
    static func migrateToV4(_ db: SQLite, checkpoint: (V4Stage) throws -> Void = { _ in }) throws {
        try createV4(db, checkpoint: checkpoint)
        try db.execute("INSERT INTO library_identity VALUES (1, ?, ?)", [.text(UUID().uuidString), .text(Repository.now())])
        try db.execute("PRAGMA application_id = \(applicationID)")
    }

    /// Schema 4 DDL only, shared by migration and the validator's expected schema so both
    /// keep the quoted `CREATE TABLE "record_versions"` text that the rename leaves behind.
    static func createV4(_ db: SQLite, checkpoint: (V4Stage) throws -> Void = { _ in }) throws {
        try rebuildRecordVersions(db, checkpoint: checkpoint)
        try db.execute("""
            CREATE TABLE version_operations (
                version_id TEXT PRIMARY KEY NOT NULL REFERENCES record_versions(id) ON DELETE RESTRICT DEFERRABLE INITIALLY DEFERRED,
                operation_json TEXT NOT NULL,
                sha256 TEXT NOT NULL
            )
            """)
        try db.execute("""
            CREATE TABLE record_notes (
                record_id TEXT PRIMARY KEY NOT NULL REFERENCES records(id) ON DELETE CASCADE,
                notes TEXT NOT NULL CHECK(length(notes) > 0),
                sha256 TEXT NOT NULL
            )
            """)
        try db.execute("""
            CREATE TABLE record_links (
                id TEXT PRIMARY KEY NOT NULL,
                record_id TEXT NOT NULL REFERENCES records(id) ON DELETE RESTRICT,
                version_id TEXT NOT NULL,
                kind TEXT NOT NULL CHECK(kind IN ('duplicate','bundle_import','backup_restore')),
                source_library_id TEXT,
                source_record_id TEXT NOT NULL,
                source_version_id TEXT NOT NULL,
                source_content_sha256 TEXT NOT NULL,
                source_file_sha256 TEXT,
                created_at TEXT NOT NULL,
                FOREIGN KEY(record_id, version_id) REFERENCES record_versions(record_id, id) ON DELETE RESTRICT
            )
            """)
        try db.execute("CREATE INDEX record_links_record ON record_links(record_id)")
        try db.execute("CREATE INDEX record_links_source ON record_links(source_record_id)")
        try db.execute("""
            CREATE TABLE scratch_records (
                record_id TEXT PRIMARY KEY NOT NULL REFERENCES records(id) ON DELETE RESTRICT,
                added_at TEXT NOT NULL
            )
            """)
        try db.execute("""
            CREATE TABLE library_identity (
                singleton INTEGER PRIMARY KEY NOT NULL CHECK(singleton = 1),
                id TEXT NOT NULL,
                created_at TEXT NOT NULL
            )
            """)
        for (table, message) in [("version_operations", "Historical versions are immutable"), ("record_links", "Record links are immutable"),
                                 ("library_identity", "Library identity is immutable"), ("imports", "Original imports are immutable")] {
            for operation in ["UPDATE", "DELETE"] {
                try db.execute("""
                    CREATE TRIGGER \(table)_no_\(operation.lowercased()) BEFORE \(operation) ON \(table)
                    BEGIN SELECT RAISE(ABORT, '\(message)'); END
                    """)
            }
        }
        try db.execute("""
            CREATE TRIGGER version_operations_sealed BEFORE INSERT ON version_operations
            WHEN EXISTS(SELECT 1 FROM record_versions WHERE id = NEW.version_id)
            BEGIN SELECT RAISE(ABORT, 'Historical versions are immutable'); END
            """)
        // REPLACE deletes conflicting rows without firing DELETE triggers unless the caller
        // enables recursive_triggers. Guard identity and explicit rowid collisions directly,
        // including on connections opened by other SQLite clients.
        for (table, key) in [("imports", "id"), ("library_identity", "singleton"), ("record_links", "id"),
                             ("records", "id"), ("record_versions", "id"), ("version_operations", "version_id")] {
            try db.execute("""
                CREATE TRIGGER \(table)_no_replace BEFORE INSERT ON \(table)
                WHEN EXISTS(SELECT 1 FROM \(table) WHERE \(key) = NEW.\(key) OR rowid = NEW.rowid)
                BEGIN SELECT RAISE(ABORT, 'Stored identity is immutable'); END
                """)
        }
        try db.execute("""
            CREATE TRIGGER version_features_no_replace BEFORE INSERT ON version_features
            WHEN EXISTS(SELECT 1 FROM version_features WHERE rowid = NEW.rowid)
            BEGIN SELECT RAISE(ABORT, 'Historical versions are immutable'); END
            """)
        try db.execute("""
            CREATE TRIGGER records_identity_no_update BEFORE UPDATE OF id, import_id, created_at ON records
            WHEN NEW.id IS NOT OLD.id OR NEW.import_id IS NOT OLD.import_id OR NEW.created_at IS NOT OLD.created_at
            BEGIN SELECT RAISE(ABORT, 'Record identity and import provenance are immutable'); END
            """)
        try checkpoint(.created)
    }

    /// The six v3 triggers whose bodies name `record_versions`.
    static let versionTriggers = ["record_versions_no_update", "record_versions_no_delete", "record_versions_append",
                                  "version_features_sealed", "record_heads_latest_insert", "record_heads_latest_update"]
    static let v3VersionColumns = "id, record_id, number, predecessor_id, origin_version_id, created_at, kind, name, original_header, " +
        "bases, length, sha256, topology, metadata_json, metadata_sha256, content_sha256"

    /// SQLite's generalized ALTER TABLE procedure: a CHECK cannot be widened in place. Every
    /// row is copied and verified (count, all columns in both directions, references) before
    /// the old table is dropped, and the triggers return with their exact stored text.
    static func rebuildRecordVersions(_ db: SQLite, checkpoint: (V4Stage) throws -> Void) throws {
        guard try db.query("PRAGMA foreign_keys").first?.int("foreign_keys") == 0,
              try db.query("PRAGMA legacy_alter_table").first?.int("legacy_alter_table") == 0 else {
            throw SeqDeckError.message("The record history rebuild requires foreign keys off and modern ALTER TABLE. Nothing was changed.")
        }
        let triggers = try db.query("SELECT name, sql FROM sqlite_master WHERE type = 'trigger' AND name IN (SELECT value FROM json_each(?)) ORDER BY rowid",
                                    [.text(try AnnotationCoding.encode(versionTriggers))])
        guard triggers.count == versionTriggers.count else { throw SeqDeckError.message("The schema 3 history guards are missing. Nothing was changed.") }
        for trigger in triggers { try db.execute("DROP TRIGGER \(trigger.string("name"))") }
        try db.execute("""
            CREATE TABLE record_versions_v4 (
                id TEXT PRIMARY KEY NOT NULL,
                record_id TEXT NOT NULL REFERENCES records(id) ON DELETE RESTRICT,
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
                FOREIGN KEY(record_id, predecessor_id) REFERENCES record_versions(record_id, id) ON DELETE RESTRICT,
                FOREIGN KEY(record_id, origin_version_id) REFERENCES record_versions(record_id, id) ON DELETE RESTRICT,
                CHECK((number = 1 AND predecessor_id IS NULL AND kind IN ('migration','import','duplicate','bundle_import')) OR
                      (number > 1 AND predecessor_id IS NOT NULL AND kind NOT IN ('migration','import','duplicate','bundle_import'))),
                CHECK((kind = 'restore' AND origin_version_id IS NOT NULL) OR
                      (kind != 'restore' AND origin_version_id IS NULL)),
                CHECK((metadata_json IS NULL AND metadata_sha256 IS NULL) OR
                      (metadata_json IS NOT NULL AND metadata_sha256 IS NOT NULL))
            )
            """)
        try db.execute("INSERT INTO record_versions_v4(\(v3VersionColumns), notes) SELECT \(v3VersionColumns), NULL FROM record_versions ORDER BY record_id, number")
        try checkpoint(.copied)
        let count = { (table: String) in try db.query("SELECT count(*) AS n FROM \(table)")[0].int("n") }
        guard try count("record_versions") == count("record_versions_v4"),
              try db.query("SELECT \(v3VersionColumns) FROM record_versions EXCEPT SELECT \(v3VersionColumns) FROM record_versions_v4 LIMIT 1").isEmpty,
              try db.query("SELECT \(v3VersionColumns) FROM record_versions_v4 EXCEPT SELECT \(v3VersionColumns) FROM record_versions LIMIT 1").isEmpty,
              try db.query("SELECT id FROM record_versions_v4 WHERE notes IS NOT NULL LIMIT 1").isEmpty,
              try db.query("PRAGMA foreign_key_check(record_versions_v4)").isEmpty else {
            throw SeqDeckError.message("The copied record history did not match the original. Nothing was changed.")
        }
        try db.execute("DROP TABLE record_versions")
        try db.execute("ALTER TABLE record_versions_v4 RENAME TO record_versions")
        try checkpoint(.renamed)
        for trigger in triggers { try db.execute(trigger.string("sql")) }
    }
}
