import Foundation
import Testing
import CSQLite
@testable import SeqDeckCore

/// Runs `body` without one guard trigger, as an external tool could, then restores it.
func guarded(_ db: SQLite, _ trigger: String, _ body: () throws -> Void) throws {
    let sql = try #require(db.query("SELECT sql FROM sqlite_master WHERE name = ?", [.text(trigger)]).first).string("sql")
    try db.execute("DROP TRIGGER \(trigger)")
    try body()
    try db.execute(sql)
}

/// Replaces a stored operation record with a consistent checksum.
func setOperation(_ db: SQLite, _ versionID: String, _ json: String) throws {
    try guarded(db, "version_operations_no_update") {
        try db.execute("UPDATE version_operations SET operation_json = ?, sha256 = ? WHERE version_id = ?",
                       [.text(json), .text(Repository.digest(Data(json.utf8))), .text(versionID)])
    }
}

func operationJSON(_ db: SQLite, _ versionID: String) throws -> String {
    try db.query("SELECT operation_json FROM version_operations WHERE version_id = ?", [.text(versionID)])[0].string("operation_json")
}

extension RepositoryTests {
    /// Frozen released v3 DDL and synthetic history with every v3 kind. Trigger bodies contain
    /// `;`, so statements are split where SQLite says they are complete.
    func releasedV3(at url: URL) throws {
        let db = try SQLite(path: url.path, mode: .snapshot)
        try executeScript(db, String(contentsOf: fixtureDirectory.appendingPathComponent("released-v3.sql"), encoding: .utf8))
        try RepositorySnapshots.validate(db)
    }

    func executeScript(_ db: SQLite, _ sql: String) throws {
        var statement = ""
        for line in sql.components(separatedBy: "\n") {
            statement += line + "\n"
            guard sqlite3_complete(statement) != 0 else { continue }
            if !statement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { try db.execute(statement) }
            statement = ""
        }
        #expect(statement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    func released(_ schema: Int, at url: URL) throws {
        switch schema {
        case 1: try releasedV1(at: url)
        case 2: try releasedV2(at: url)
        default: try releasedV3(at: url)
        }
    }

    func textRows(_ db: SQLite, _ sql: String) throws -> [[String: String]] {
        try db.query(sql).map { row in
            row.mapValues { value in
                switch value {
                case .text(let text): return "text:" + text
                case .integer(let number): return "integer:" + String(number)
                case .blob(let data): return "blob:" + data.base64EncodedString()
                case .null: return "null"
                }
            }
        }
    }

    /// Exact stored schema text, for byte-identical rollback checks.
    func storedSchema(_ db: SQLite) throws -> [String] {
        try db.query("SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY type, name").map {
            [$0.string("type"), $0.string("name"), $0.string("tbl_name"), $0.string("sql")].joined(separator: "|")
        }
    }

    /// Every table a schema has, with a deterministic order, for row-equality checks.
    func contentTables(_ schema: Int) -> [(String, String)] {
        var tables = [("folders", "id"), ("imports", "id"), ("records", "id")]
        if schema >= 2 { tables += [("record_metadata", "record_id"), ("features", "id")] }
        if schema >= 3 { tables += [("version_features", "version_id, feature_id"), ("record_heads", "record_id")] }
        return tables
    }

    func pragma(_ db: SQLite, _ name: String) throws -> Int { try db.query("PRAGMA \(name)").first?.int(name) ?? -1 }

    /// Appends a version with a consistent projection but none of the kind checks, as an
    /// external tool could; validators must still judge it.
    @discardableResult
    func forceAppend(_ db: SQLite, recordID: String, kind: RecordVersionKind, operation: VersionOperation?,
                     content change: (RecordVersionContent) -> RecordVersionContent) throws -> String {
        try db.transaction {
            let current = try VersionStorage.current(db, recordID: recordID)
            let content = change(current.content)
            let version = try VersionStorage.insert(db, recordID: recordID, number: current.number + 1, predecessorID: current.id, originVersionID: nil,
                                                    kind: kind, createdAt: Repository.now(), content: content, operation: operation)
            try db.execute("UPDATE records SET name = ?, bases = ?, length = ?, sha256 = ?, topology = ? WHERE id = ?",
                           [.text(content.name), .text(content.bases), .integer(content.bases.utf8.count), .text(version.sha256),
                            .text(content.topology.rawValue), .text(recordID)])
            try db.execute("DELETE FROM features WHERE record_id = ?", [.text(recordID)])
            for feature in content.features {
                let json = try AnnotationCoding.encode(feature)
                try db.execute("INSERT INTO features VALUES (?, ?, ?, ?, ?, ?, ?)", [.text(feature.id), .text(recordID), .integer(feature.ordinal),
                               .text(feature.label), .text(feature.searchNames), .text(json), .text(Repository.digest(Data(json.utf8)))])
            }
            try db.execute("DELETE FROM record_notes WHERE record_id = ?", [.text(recordID)])
            if let notes = content.notes {
                try db.execute("INSERT INTO record_notes VALUES (?, ?, ?)", [.text(recordID), .text(notes), .text(Repository.digest(Data(notes.utf8)))])
            }
            try db.execute("UPDATE record_heads SET current_version_id = ? WHERE record_id = ?", [.text(version.id), .text(recordID)])
            return version.id
        }
    }

    // MARK: Migration

    @Test func releasedSchemasMigrateToV4PreservingEveryRowAndHistory() async throws {
        for schema in [1, 2, 3] {
            let url = directory.appendingPathComponent("v4-from-v\(schema).sqlite")
            try released(schema, at: url)
            let before = try SQLite(path: url.path)
            var rows = [String: [[String: String]]]()
            for (table, order) in contentTables(schema) { rows[table] = try textRows(before, "SELECT * FROM \(table) ORDER BY \(order)") }
            let oldVersions = schema == 3 ? try textRows(before, "SELECT \(RepositorySchema.v3VersionColumns) FROM record_versions ORDER BY record_id, number") : []
            before.close()
            let repo = try Repository(url: url, upgrade: .approved(from: schema))
            let after = try SQLite(path: url.path)
            #expect(try pragma(after, "user_version") == 4)
            #expect(try pragma(after, "application_id") == RepositorySchema.applicationID)
            for (table, order) in contentTables(schema) {
                #expect(try textRows(after, "SELECT * FROM \(table) ORDER BY \(order)") == rows[table], "table \(table) from v\(schema)")
            }
            if schema == 3 {
                #expect(try textRows(after, "SELECT \(RepositorySchema.v3VersionColumns) FROM record_versions ORDER BY record_id, number") == oldVersions)
                // Content checksums of v3 versions are unchanged by the new optional notes field.
                for row in try after.query("SELECT id FROM record_versions") { _ = try await repo.version(id: row.string("id")) }
                #expect(try await repo.versionIDs(recordID: "22222222-2222-4222-8222-222222222222").count == 6)
                let kinds = Set(try after.query("SELECT kind FROM record_versions").map { $0.string("kind") })
                #expect(kinds == ["migration", "import", "rename", "annotation", "undo", "redo", "restore"])
            }
            #expect(try after.query("SELECT id FROM record_versions WHERE notes IS NOT NULL").isEmpty)
            for table in ["version_operations", "record_notes", "record_links", "scratch_records"] {
                #expect(try after.query("SELECT * FROM \(table)").isEmpty, "\(table) invents no history")
            }
            let identity = try after.query("SELECT * FROM library_identity")
            #expect(identity.count == 1 && UUID(uuidString: identity[0].string("id")) != nil)
            #expect(try after.query("SELECT sql FROM sqlite_master WHERE name = 'record_versions'")[0].string("sql").hasPrefix("CREATE TABLE \"record_versions\""))
            #expect(try await repo.integrityCheck() == "ok")
            #expect(try await repo.pragmaValue("foreign_keys") == 1)
            try RepositorySnapshots.validate(after)
            let backups = try FileManager.default.contentsOfDirectory(at: repo.backupDirectory, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.contains("pre-migration-v\(schema)") }
            #expect(backups.count == 1)
            let backup = try SQLite(path: try #require(backups.first).path, mode: .readOnly)
            #expect(try pragma(backup, "user_version") == schema && pragma(backup, "application_id") == 0)
            #expect(try textRows(backup, "SELECT * FROM records ORDER BY id") == rows["records"])
            try RepositorySnapshots.validate(backup)
            // Reopening a v4 library migrates nothing and keeps the identity.
            after.close()
            await repo.closeForRelaunch()
            _ = try Repository(url: url)
            #expect(try SQLite(path: url.path, mode: .readOnly).query("SELECT id FROM library_identity")[0].string("id") == identity[0].string("id"))
        }
    }

    @Test func freshV4SchemaTextEqualsMigratedV4() throws {
        _ = try Repository(url: databaseURL)
        let migratedURL = directory.appendingPathComponent("migrated.sqlite")
        try releasedV3(at: migratedURL)
        _ = try Repository(url: migratedURL, upgrade: .approved(from: 3))
        func normalized(_ db: SQLite) throws -> [String] {
            try db.query("SELECT type, name, sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name").map {
                $0.string("type") + ":" + $0.string("name") + ":" + $0.string("sql").split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            }
        }
        let fresh = try SQLite(path: databaseURL.path), migrated = try SQLite(path: migratedURL.path)
        #expect(try normalized(fresh) == normalized(migrated))
        // Released tables keep the stored text they were created with (indentation varied
        // across releases); everything the v4 step writes is byte-identical.
        let v4Objects = "SELECT type, name, sql FROM sqlite_master WHERE tbl_name IN ('record_versions', 'version_operations', 'record_notes', " +
            "'record_links', 'scratch_records', 'library_identity') AND type != 'trigger' OR name IN ('imports_no_update', 'imports_no_delete') ORDER BY type, name"
        #expect(try textRows(fresh, v4Objects) == textRows(migrated, v4Objects))
        #expect(try pragma(fresh, "application_id") == RepositorySchema.applicationID)
        #expect(try fresh.query("SELECT * FROM library_identity").count == 1)
        let names = Set(try fresh.query("SELECT name FROM sqlite_master WHERE type = 'trigger'").map { $0.string("name") })
        #expect(names.isSuperset(of: RepositorySchema.versionTriggers + ["imports_no_update", "imports_no_delete", "version_operations_sealed",
                                                                         "record_links_no_update", "library_identity_no_delete"]))
    }

    @Test func injectedFailuresAtEachV4StageRollBackEverything() throws {
        enum Injected: Error { case failure }
        let stages: [RepositorySchema.V4Stage] = [.copied, .renamed, .created]
        for (index, stage) in stages.enumerated() {
            let url = directory.appendingPathComponent("stage-\(index).sqlite")
            try releasedV3(at: url)
            let db = try SQLite(path: url.path)
            let legacy = try pragma(db, "legacy_alter_table")
            let schema = try storedSchema(db)
            var rows = [String: [[String: String]]]()
            for (table, order) in contentTables(3) + [("record_versions", "id")] { rows[table] = try textRows(db, "SELECT * FROM \(table) ORDER BY \(order)") }
            let backups = directory.appendingPathComponent("stage-backups-\(index)")
            #expect(throws: (any Error).self) {
                try Migrations.apply(db, current: 3, target: 4, upgrade: .approved(from: 3), backupDirectory: backups, steps: [4: { connection in
                    try RepositorySchema.migrateToV4(connection, checkpoint: { if $0 == stage { throw Injected.failure } })
                }])
            }
            #expect(try pragma(db, "user_version") == 3 && pragma(db, "application_id") == 0)
            #expect(try storedSchema(db) == schema)
            for (table, order) in contentTables(3) + [("record_versions", "id")] {
                #expect(try textRows(db, "SELECT * FROM \(table) ORDER BY \(order)") == rows[table])
            }
            #expect(try pragma(db, "foreign_keys") == 1 && pragma(db, "legacy_alter_table") == legacy)
            try RepositorySnapshots.validate(db)
            let snapshots = try FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)
            #expect(snapshots.count == 1)
            try RepositorySnapshots.validate(SQLite(path: try #require(snapshots.first).path, mode: .readOnly))
            // The same connection then upgrades normally.
            try Migrations.apply(db, current: 3, target: 4, upgrade: .approved(from: 3), backupDirectory: backups, steps: RepositorySchema.migrations)
            #expect(try pragma(db, "user_version") == 4 && pragma(db, "foreign_keys") == 1 && pragma(db, "legacy_alter_table") == legacy)
        }
    }

    @Test func copyVerificationAndPostMigrationValidationCatchTampering() throws {
        let tamperings: [(RepositorySchema.V4Stage, String)] = [
            // A step that silently drops or alters a copied row is caught before the old table is dropped.
            (.copied, "DELETE FROM record_versions_v4 WHERE rowid = (SELECT max(rowid) FROM record_versions_v4)"),
            (.copied, "UPDATE record_versions_v4 SET created_at = '2000-01-01T00:00:00Z' WHERE number = 2"),
            (.copied, "UPDATE record_versions_v4 SET notes = 'invented' WHERE number = 1"),
            // A row tampered after the rename (before guards return) fails full validation.
            (.renamed, "UPDATE record_versions SET name = 'Tampered inside the step' WHERE number = 1")
        ]
        for (index, (stage, sql)) in tamperings.enumerated() {
            let url = directory.appendingPathComponent("tamper-\(index).sqlite")
            try releasedV3(at: url)
            let db = try SQLite(path: url.path)
            let schema = try storedSchema(db)
            let versions = try textRows(db, "SELECT * FROM record_versions ORDER BY id")
            #expect(throws: (any Error).self) {
                try Migrations.apply(db, current: 3, target: 4, upgrade: .approved(from: 3), backupDirectory: self.directory.appendingPathComponent("tamper-backups-\(index)"), steps: [4: { connection in
                    try RepositorySchema.migrateToV4(connection, checkpoint: { if $0 == stage { try connection.execute(sql) } })
                }])
            }
            #expect(try pragma(db, "user_version") == 3 && storedSchema(db) == schema && pragma(db, "foreign_keys") == 1)
            #expect(try textRows(db, "SELECT * FROM record_versions ORDER BY id") == versions)
        }
    }

    @Test func blockedBackupAndNewerSchemasLeaveLibrariesUntouched() async throws {
        try releasedV3(at: databaseURL)
        let blocked = try file("blocked-v4-backups", "Synthetic blocking file")
        let original = try Data(contentsOf: databaseURL)
        #expect(throws: (any Error).self) { try Repository(url: self.databaseURL, backupDirectory: blocked, upgrade: .approved(from: 3)) }
        #expect(try Data(contentsOf: databaseURL) == original)
        let db = try SQLite(path: databaseURL.path)
        #expect(try pragma(db, "user_version") == 3 && pragma(db, "foreign_keys") == 1)
        #expect(try db.query("SELECT name FROM sqlite_master WHERE name = 'record_notes'").isEmpty)
        try RepositorySnapshots.validate(db)
        // A newer schema is refused and never reset.
        let newer = directory.appendingPathComponent("newer.sqlite")
        _ = try Repository(url: newer)
        try SQLite(path: newer.path).execute("PRAGMA user_version = 5")
        let newerBytes = try Data(contentsOf: newer)
        #expect(throws: (any Error).self) { try Repository(url: newer) }
        #expect(try Data(contentsOf: newer) == newerBytes)
        #expect(throws: (any Error).self) {
            try Migrations.apply(db, current: 5, target: 4, upgrade: .approved(from: 5), backupDirectory: self.directory, steps: RepositorySchema.migrations)
        }
        // Newer, unrelated-application and pre-v4-with-ID backups are refused by restore.
        let repo = try Repository(url: directory.appendingPathComponent("live.sqlite"))
        let ids = try await repo.importFASTA(urls: [file(">keep\nACGT\n")], folderID: nil)
        for (index, mutation) in ["PRAGMA user_version = 5", "PRAGMA application_id = 1396984642", "PRAGMA application_id = 0"].enumerated() {
            let backup = try await repo.backup(to: directory.appendingPathComponent("refused-\(index).sqlite"))
            try SQLite(path: backup.path, mode: .snapshot).execute(mutation)
            #expect(throws: (any Error).self) { try RepositorySnapshots.validate(SQLite(path: backup.path, mode: .readOnly)) }
            await #expect(throws: (any Error).self) { try await repo.restore(from: backup) }
            #expect(try await repo.record(id: ids[0]).bases == "ACGT")
        }
        let v3 = directory.appendingPathComponent("v3-with-id.sqlite")
        try releasedV3(at: v3)
        try SQLite(path: v3.path, mode: .snapshot).execute("PRAGMA application_id = 1396984658")
        await #expect(throws: (any Error).self) { try await repo.restore(from: v3) }
    }

    @Test func v4ForeignKeysAndGuardsAreEnforcedByTheLinkedSQLite() async throws {
        try releasedV3(at: databaseURL)
        let repo = try Repository(url: databaseURL, upgrade: .approved(from: 3))
        let live = "22222222-2222-4222-8222-222222222222", trashed = "55555555-5555-4555-8555-555555555555"
        let first = try await repo.versionIDs(recordID: live)[0], other = try await repo.record(id: trashed).versionID
        let head = try await repo.record(id: live).versionID
        _ = try await repo.setNotes(recordID: live, notes: "Guarded notes", expectedCurrentVersionID: head)
        let notesVersion = try await repo.record(id: live).versionID
        let copy = try await repo.duplicateRecord(id: live, name: "Guarded copy", folderID: nil)
        let db = try SQLite(path: databaseURL.path)
        #expect(try pragma(db, "foreign_keys") == 1)
        let rejected: [(String, [SQLValue])] = [
            ("UPDATE record_versions SET name = 'tampered' WHERE id = ?", [.text(first)]),
            ("DELETE FROM record_versions WHERE id = ?", [.text(first)]),
            ("INSERT OR REPLACE INTO record_versions SELECT * FROM record_versions WHERE id = ?", [.text(first)]),
            ("UPDATE version_features SET label = 'tampered' WHERE version_id = ?", [.text(first)]),
            ("INSERT INTO version_features SELECT ?, feature_id, ordinal + 100, label, search_names, feature_json, sha256 FROM version_features WHERE version_id = ? LIMIT 1",
             [.text(first), .text(first)]),
            ("INSERT INTO version_operations VALUES (?, '{}', 'x')", [.text(first)]),
            ("UPDATE record_links SET source_record_id = record_id WHERE record_id = ?", [.text(copy)]),
            ("DELETE FROM record_links WHERE record_id = ?", [.text(copy)]),
            ("UPDATE library_identity SET id = ?", [.text(UUID().uuidString)]),
            ("DELETE FROM library_identity", []),
            ("INSERT INTO library_identity VALUES (2, ?, '2026-01-01T00:00:00Z')", [.text(UUID().uuidString)]),
            ("UPDATE imports SET filename = 'renamed'", []),
            ("DELETE FROM imports", []),
            ("UPDATE record_heads SET current_version_id = ? WHERE record_id = ?", [.text(other), .text(live)]),
            ("UPDATE record_heads SET current_version_id = ? WHERE record_id = ?", [.text(first), .text(live)]),
            ("DELETE FROM records WHERE id = ?", [.text(live)]),
            ("INSERT INTO scratch_records VALUES (?, '2026-01-01T00:00:00Z')", [.text(UUID().uuidString)]),
            ("INSERT INTO record_notes VALUES (?, 'x', 'x')", [.text(UUID().uuidString)]),
            ("INSERT INTO record_notes VALUES (?, '', 'x')", [.text(trashed)])
        ]
        for (sql, values) in rejected { #expect(throws: (any Error).self, "\(sql)") { try db.execute(sql, values) } }
        // The widened CHECK keeps refusing unknown kinds (there is no bundle_merge) and misplaced initial kinds.
        for kind in ["bundle_merge", "duplicate"] {
            #expect(throws: (any Error).self) {
                try db.execute("""
                    INSERT INTO record_versions SELECT ?, record_id, number + 1, id, NULL, created_at, ?, name, original_header,
                        bases, length, sha256, topology, metadata_json, metadata_sha256, content_sha256, notes FROM record_versions WHERE id = ?
                    """, [.text(UUID().uuidString), .text(kind), .text(notesVersion)])
            }
        }
        // Self and child foreign keys still resolve to the rebuilt table, immediately and deferred.
        try db.execute("BEGIN IMMEDIATE")
        try db.execute("DROP TRIGGER record_versions_append")
        #expect(throws: (any Error).self) {
            try db.execute("""
                INSERT INTO record_versions SELECT ?, record_id, number + 1, ?, NULL, created_at, 'rename', name, original_header,
                    bases, length, sha256, topology, metadata_json, metadata_sha256, content_sha256, notes FROM record_versions WHERE id = ?
                """, [.text(UUID().uuidString), .text(UUID().uuidString), .text(notesVersion)])
        }
        try db.execute("ROLLBACK")
        for sql in ["INSERT INTO version_features SELECT ?, feature_id, ordinal, label, search_names, feature_json, sha256 FROM version_features LIMIT 1",
                    "INSERT INTO version_operations VALUES (?, '{}', 'x')"] {
            try db.execute("BEGIN IMMEDIATE")
            try db.execute(sql, [.text(UUID().uuidString)])
            #expect(throws: (any Error).self) { try db.execute("COMMIT") }
            try? db.execute("ROLLBACK")
        }
        #expect(try db.query("PRAGMA foreign_key_check").isEmpty)
        #expect(try await repo.integrityCheck() == "ok")
        try RepositorySnapshots.validate(db)
    }

    // MARK: Backup and restore

    @Test func v4BackupRoundTripAndOlderBackupsUpgradePrivately() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await repo.importSequences(urls: [genbank()], folderID: nil)[0]
        _ = try await repo.setNotes(recordID: id, notes: "Round-trip notes\nsecond line", expectedCurrentVersionID: repo.record(id: id).versionID)
        let copy = try await repo.duplicateRecord(id: id, name: "Round-trip copy", folderID: nil, scratch: true)
        let identity = try await repo.libraryIdentity()
        let backup = try await repo.backup()
        let snapshot = try SQLite(path: backup.path, mode: .readOnly)
        #expect(try pragma(snapshot, "user_version") == 4 && pragma(snapshot, "application_id") == RepositorySchema.applicationID)
        try RepositorySnapshots.validate(snapshot)
        let before = try await repo.record(id: copy)
        _ = try await repo.setNotes(recordID: id, notes: nil, expectedCurrentVersionID: repo.record(id: id).versionID)
        try await repo.moveRecords(ids: [copy], toFolderID: nil)
        _ = try await repo.restore(from: backup)
        #expect(try await repo.record(id: id).notes == "Round-trip notes\nsecond line")
        #expect(try await repo.record(id: copy).summary == before.summary)
        #expect(try await repo.record(id: copy).summary.isScratch)
        #expect(try await repo.recordLinks(recordID: copy).count == 1)
        #expect(try await repo.libraryIdentity() == identity)
        #expect(try await repo.pragmaValue("foreign_keys") == 1)
        try RepositorySnapshots.validate(SQLite(path: databaseURL.path))
        for schema in [1, 2, 3] {
            let old = directory.appendingPathComponent("old-backup-v\(schema).sqlite")
            try released(schema, at: old)
            let bytes = try Data(contentsOf: old)
            _ = try await repo.restore(from: old)
            #expect(try Data(contentsOf: old) == bytes)
            let live = try SQLite(path: databaseURL.path)
            #expect(try pragma(live, "user_version") == 4 && pragma(live, "application_id") == RepositorySchema.applicationID)
            let historical = try await repo.record(id: "22222222-2222-4222-8222-222222222222")
            #expect(try await repo.versionIDs(recordID: historical.id).count == (schema == 3 ? 6 : 1))
            #expect(try await repo.pragmaValue("foreign_keys") == 1)
            #expect(try await repo.integrityCheck() == "ok")
            try RepositorySnapshots.validate(live)
            if schema == 3 {
                let damaged = try file("unopened-v3.sqlite", "Synthetic damaged database")
                let (recovered, _) = try Repository.recoverUnopened(at: damaged, from: old)
                #expect(try await recovered.versionIDs(recordID: historical.id).count == 6)
                #expect(try Data(contentsOf: old) == bytes)
            }
        }
    }

    // MARK: Validators

    @Test func validatorsRejectTamperedSchema4Rows() async throws {
        let repo = try Repository(url: databaseURL)
        let folder = try await repo.createFolder(name: "Validator folder", parentID: nil)
        let id = try await repo.importFASTA(urls: [file(">Validator record\nACGTACGTAC\n")], folderID: nil)[0]
        _ = try await repo.commitAnnotations(baseline: repo.annotationSnapshot(recordID: id), features: [
            AnnotationForms.newFeature(type: "misc_feature", label: "Kept", location: "2..5", length: 10)
        ], name: "Add")
        _ = try await repo.setTopology(recordID: id, to: .circular, expectedCurrentVersionID: repo.record(id: id).versionID)
        _ = try await repo.setNotes(recordID: id, notes: "Validator notes", expectedCurrentVersionID: repo.record(id: id).versionID)
        try await repo.undoContent(recordID: id)
        let copy = try await repo.duplicateRecord(id: id, name: "Validator copy", folderID: nil)
        let scratch = try await repo.createRecords(pastedText: "ACGT", folderID: nil, scratch: true)[0]
        _ = try await repo.setNotes(recordID: scratch, notes: "Scratch notes", expectedCurrentVersionID: repo.record(id: scratch).versionID)
        let current = try await repo.record(id: id)
        let versions = try await repo.versionIDs(recordID: id)
        let topologyVersion = versions[2], undoVersion = try #require(versions.last)
        let copyVersion = try await repo.record(id: copy).versionID
        let scenarios: [(String, (SQLite) throws -> Void)] = [
            ("missing trigger", { try $0.execute("DROP TRIGGER version_operations_sealed") }),
            ("extra trigger", { try $0.execute("CREATE TRIGGER unwanted AFTER INSERT ON scratch_records BEGIN SELECT 1; END") }),
            ("wrong application ID", { try $0.execute("PRAGMA application_id = 0") }),
            ("operation row on an annotation", { db in
                let json = #"{"format":1,"kind":"annotation"}"#
                try db.execute("BEGIN IMMEDIATE")
                try guarded(db, "version_operations_sealed") {
                    try db.execute("INSERT INTO version_operations VALUES (?, ?, ?)", [.text(versions[1]), .text(json), .text(Repository.digest(Data(json.utf8)))])
                }
                try db.execute("COMMIT")
            }),
            ("missing set_topology row", { db in try guarded(db, "version_operations_no_delete") { try db.execute("DELETE FROM version_operations WHERE version_id = ?", [.text(topologyVersion)]) } }),
            ("operation checksum", { db in try guarded(db, "version_operations_no_update") { try db.execute("UPDATE version_operations SET sha256 = 'x' WHERE version_id = ?", [.text(topologyVersion)]) } }),
            ("consistent but false topology record", { db in try setOperation(db, topologyVersion, operationJSON(db, topologyVersion).replacingOccurrences(of: "\"from\":\"unknown\"", with: "\"from\":\"linear\"")) }),
            ("newer operation format", { db in try setOperation(db, topologyVersion, operationJSON(db, topologyVersion).replacingOccurrences(of: "\"format\":1", with: "\"format\":2")) }),
            ("non-canonical operation", { db in try setOperation(db, topologyVersion, operationJSON(db, topologyVersion).replacingOccurrences(of: "{", with: "{\"extra\":1,")) }),
            ("undo that reproduces the wrong version", { db in try setOperation(db, undoVersion, operationJSON(db, undoVersion).replacingOccurrences(of: versions[3], with: versions[1])) }),
            ("duplicate feature map", { db in
                let json = try operationJSON(db, copyVersion)
                let features = try #require(try VersionStorage.load(db, versionID: copyVersion).content.features.first)
                try setOperation(db, copyVersion, json.replacingOccurrences(of: "\"\(features.id)\":", with: "\"\(UUID().uuidString)\":"))
            }),
            ("notes version that changes DNA", { db in
                try self.forceAppend(db, recordID: id, kind: .notes, operation: nil) { $0.replacing(bases: "TTTTTTTTTT", notes: .some("Changed with DNA")) }
            }),
            ("notes projection", { db in try db.execute("UPDATE record_notes SET notes = 'Other', sha256 = ? WHERE record_id = ?", [.text(Repository.digest(Data("Other".utf8))), .text(scratch)]) }),
            ("notes projection without head notes", { db in
                try db.execute("INSERT INTO record_notes VALUES (?, 'Other', ?)", [.text(id), .text(Repository.digest(Data("Other".utf8)))])
            }),
            ("missing notes projection", { db in try db.execute("DELETE FROM record_notes WHERE record_id = ?", [.text(scratch)]) }),
            ("scratch record in a folder", { db in try db.execute("UPDATE records SET folder_id = ? WHERE id = ?", [.text(folder), .text(scratch)]) }),
            ("link to another record's version", { db in
                try db.execute("PRAGMA foreign_keys = OFF")
                try guarded(db, "record_links_no_update") { try db.execute("UPDATE record_links SET version_id = ? WHERE record_id = ?", [.text(current.versionID), .text(copy)]) }
            }),
            ("missing library identity", { db in try guarded(db, "library_identity_no_delete") { try db.execute("DELETE FROM library_identity") } }),
            ("set_topology whose removals do not match its features", { db in
                try self.forceAppend(db, recordID: id, kind: .setTopology,
                                     operation: .setTopology(TopologyOperation(from: .circular, to: .linear, removedFeatureIDs: [current.features[0].id]))) {
                    $0.replacing(topology: .linear)
                }
            }),
            ("dna_edit without its operation record", { db in
                try self.forceAppend(db, recordID: id, kind: .dnaEdit, operation: nil) { $0.replacing(bases: "ACGTACGTAA") }
            })
        ]
        for (index, (name, damage)) in scenarios.enumerated() {
            let backup = try await repo.backup(to: directory.appendingPathComponent("v4-invalid-\(index).sqlite"))
            let db = try SQLite(path: backup.path, mode: .snapshot)
            try damage(db)
            #expect(throws: (any Error).self, "\(name)") { try RepositorySnapshots.validate(db) }
            await #expect(throws: (any Error).self, "\(name)") { try await repo.restore(from: backup) }
            #expect(try await repo.record(id: id).versionID == current.versionID)
            #expect(try await repo.versionIDs(recordID: id) == versions)
        }
        #expect(try await repo.integrityCheck() == "ok")
        try RepositorySnapshots.validate(SQLite(path: databaseURL.path))
    }

    @Test func dnaVersionsReplayThroughTheEngineAndRefuseTampering() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await repo.importFASTA(urls: [file(">Replay record\nACGTACGTAC\n")], folderID: nil)[0]
        _ = try await repo.commitAnnotations(baseline: repo.annotationSnapshot(recordID: id), features: [
            AnnotationForms.newFeature(type: "misc_feature", label: "Moves", location: "6..9", length: 10)
        ], name: "Add")
        let before = try await repo.record(id: id)
        let edit = EditScript([.replace(start: 4, end: 5, bases: "TTT")])
        let editID = try #require(try await repo.commitDNAOperation(.edit(edit), recordID: id, expectedCurrentVersionID: before.versionID))
        let edited = try await repo.version(id: editID)
        #expect(edited.content.bases == "ACGTTTTCGTAC" && edited.content.features[0].rawLocation == "8..11")
        try validateLibrary()
        let predecessor = try await repo.version(id: before.versionID)
        let record = DNAChangeRecord(kind: .dnaEdit, script: edit, options: EditOptions(), removed: [], paste: nil, accepted: nil)
        #expect(try await repo.versionOperation(versionID: editID) == .dnaChange(record))
        // A correct version written by another tool validates: validation recomputes, it does not trust the writer.
        let external = try await repo.backup(to: directory.appendingPathComponent("external.sqlite"))
        let externalDB = try SQLite(path: external.path, mode: .snapshot)
        let second = EditScript([.replace(start: 0, end: 2, bases: "")])
        let secondRecord = DNAChangeRecord(kind: .dnaEdit, script: second, options: EditOptions(), removed: [], paste: nil, accepted: nil)
        let secondContent = try DNAOperation.edit(second).plan(on: edited.content).apply()
        try forceAppend(externalDB, recordID: id, kind: .dnaEdit, operation: .dnaChange(secondRecord)) { _ in secondContent }
        try RepositorySnapshots.validate(externalDB)
        // Tampered records, bases and features with consistent checksums are refused, as is restoring them.
        let json = try operationJSON(SQLite(path: databaseURL.path), editID)
        let damages: [(String, (SQLite) throws -> Void)] = [
            ("script text", { db in try setOperation(db, editID, json.replacingOccurrences(of: "\"TTT\"", with: "\"TTA\"")) }),
            ("script coordinates", { db in try setOperation(db, editID, json.replacingOccurrences(of: "\"start\":4", with: "\"start\":3")) }),
            ("invented removal", { db in
                try setOperation(db, editID, json.replacingOccurrences(of: "\"removed\":[]", with: "\"removed\":[{\"id\":\"\(before.features[0].id)\"}]"))
            }),
            ("newer format", { db in try setOperation(db, editID, json.replacingOccurrences(of: "\"format\":1", with: "\"format\":2")) }),
            ("non-canonical record", { db in try setOperation(db, editID, json.replacingOccurrences(of: "{\"accepted\"", with: "{\"extra\":1,\"accepted\"")
                .replacingOccurrences(of: "{\"format\"", with: "{\"extra\":1,\"format\"")) }),
            ("missing record", { db in try guarded(db, "version_operations_no_delete") { try db.execute("DELETE FROM version_operations WHERE version_id = ?", [.text(editID)]) } }),
            ("bases that do not replay", { db in
                try self.forceAppend(db, recordID: id, kind: .dnaEdit, operation: .dnaChange(secondRecord)) { _ in secondContent.replacing(bases: "GTTTTCGTAA") }
            }),
            ("a feature dropped without a recorded removal", { db in
                try self.forceAppend(db, recordID: id, kind: .dnaEdit, operation: .dnaChange(secondRecord)) { _ in secondContent.replacing(features: Array(secondContent.features.dropFirst())) }
            }),
            ("an edit that also renames", { db in
                try self.forceAppend(db, recordID: id, kind: .dnaEdit, operation: .dnaChange(secondRecord)) { _ in secondContent.replacing(name: "Renamed by an edit") }
            }),
            ("an edit that also changes notes", { db in
                try self.forceAppend(db, recordID: id, kind: .dnaEdit, operation: .dnaChange(secondRecord)) { _ in secondContent.replacing(notes: .some("Notes by an edit")) }
            }),
            ("a script stored under another kind", { db in
                let wrong = DNAChangeRecord(kind: .reverseComplement, script: second, options: EditOptions(), removed: [], paste: nil, accepted: nil)
                try self.forceAppend(db, recordID: id, kind: .reverseComplement, operation: .dnaChange(wrong)) { _ in secondContent }
            }),
            ("set origin on linear DNA", { db in
                let rotate = DNAChangeRecord(kind: .setOrigin, script: EditScript([.rotate(origin: 2)]), options: EditOptions(), removed: [], paste: nil, accepted: nil)
                try self.forceAppend(db, recordID: id, kind: .setOrigin, operation: .dnaChange(rotate)) { $0.replacing(bases: "GTTTTCGTACAC") }
            })
        ]
        // Validation is deliberately independent of the current feature engine, so an improved
        // engine can never make an existing library unreadable: self-consistent feature
        // placement and Extend choices are the commit's engine check, not the validator's.
        let engineIndependent: [(String, (SQLite) throws -> Void)] = [
            ("features the engine would place elsewhere", { db in
                let moved = try secondContent.features.map { $0.replacing(rawLocation: "7..10", location: try LocationParser.parse("7..10", length: 10)) }
                try self.forceAppend(db, recordID: id, kind: .dnaEdit, operation: .dnaChange(secondRecord)) { _ in secondContent.replacing(features: moved) }
            })
        ]
        for (index, (name, damage)) in engineIndependent.enumerated() {
            let backup = try await repo.backup(to: directory.appendingPathComponent("engine-independent-\(index).sqlite"))
            let db = try SQLite(path: backup.path, mode: .snapshot)
            try damage(db)
            #expect(throws: Never.self, "\(name)") { try RepositorySnapshots.validate(db) }
        }
        for (index, (name, damage)) in damages.enumerated() {
            let backup = try await repo.backup(to: directory.appendingPathComponent("replay-damage-\(index).sqlite"))
            let db = try SQLite(path: backup.path, mode: .snapshot)
            try damage(db)
            #expect(throws: (any Error).self, "\(name)") { try RepositorySnapshots.validate(db) }
            await #expect(throws: (any Error).self, "\(name)") { try await repo.restore(from: backup) }
            #expect(try await repo.record(id: id).versionID == editID)
        }
        #expect(predecessor.content.bases == "ACGTACGTAC")
        #expect(try await repo.integrityCheck() == "ok")
        try validateLibrary()
    }

    @Test func operationRecordsAreCanonicalAndRefuseNewerFormats() throws {
        let operations: [VersionOperation] = [
            .imported(ImportOrigin(source: .pastedText, declaredTopology: .circular)),
            .imported(ImportOrigin(source: .file, declaredTopology: .linear)),
            .setTopology(TopologyOperation(from: .circular, to: .linear, removedFeatureIDs: [UUID().uuidString])),
            .undo(ContentStep(reproduces: "a", before: "a", after: "b")),
            .redo(ContentStep(reproduces: "b", before: "a", after: "b")),
            .duplicate(SourceCopy(sourceLibraryID: nil, sourceRecordID: UUID().uuidString, sourceVersionID: UUID().uuidString,
                                  sourceContentSHA256: String(repeating: "a", count: 64), sourceName: "Name / with \"quotes\"", featureIDs: ["n": "s"]))
        ]
        for operation in operations {
            let json = try operation.encoded()
            #expect(json.hasPrefix("{") && json.contains("\"format\":1") && json.contains("\"kind\":\"\(operation.kind.rawValue)\""))
            #expect(try VersionOperation.decode(json, kind: operation.kind) == operation)
            #expect(throws: (any Error).self) { try VersionOperation.decode(json.replacingOccurrences(of: "\"format\":1", with: "\"format\":2"), kind: operation.kind) }
            #expect(throws: (any Error).self) { try VersionOperation.decode(json, kind: .notes) }
            #expect(throws: (any Error).self) { try VersionOperation.decode(json.replacingOccurrences(of: "{", with: "{ "), kind: operation.kind) }
        }
        do {
            _ = try VersionOperation.decode(#"{"format":2,"kind":"dna_edit"}"#, kind: .dnaEdit)
            Issue.record("A newer format must be refused")
        } catch { #expect(error.localizedDescription.contains("newer SeqDeck")) }
        #expect(throws: (any Error).self) {
            try VersionOperation.dnaChange(DNAChangeRecord(kind: .notes, script: EditScript(), options: EditOptions(), removed: [], paste: nil, accepted: nil)).encoded()
        }
        let dna = VersionOperation.dnaChange(DNAChangeRecord(kind: .dnaEdit, script: EditScript([.replace(start: 1, end: 2, bases: "")]),
                                                             options: EditOptions(removedFeatureIDs: ["b", "a"]),
                                                             removed: [RemovedFeature(id: "a", blocked: .unresolvedLocation), RemovedFeature(id: "b", blocked: nil)],
                                                             paste: nil, accepted: nil))
        let dnaJSON = try dna.encoded()
        #expect(dnaJSON == #"{"format":1,"kind":"dna_edit","options":{"extensions":[],"removedFeatureIDs":["a","b"]},"removed":[{"blocked":"unresolved_location","id":"a"},{"id":"b"}],"script":{"steps":[{"bases":"","end":2,"op":"replace","start":1}]}}"#)
        #expect(try VersionOperation.decode(dnaJSON, kind: .dnaEdit) == dna)
        #expect(throws: (any Error).self) { try VersionOperation.decode(dnaJSON, kind: .paste) }
        #expect(throws: (any Error).self) { try VersionOperation.decode(dnaJSON.replacingOccurrences(of: "\"format\":1,", with: "\"format\":1,\"x\":0,"), kind: .dnaEdit) }
        #expect(RecordVersionKind.allCases.filter(\.isInitial) == [.migration, .imported, .duplicate, .bundleImport])
        // Content without notes encodes exactly as schema 3 did, so its checksum is unchanged.
        let content = RecordVersionContent(name: "n", originalHeader: "h", bases: "ACGT", topology: .linear, metadata: nil, features: [], notes: nil)
        #expect(try AnnotationCoding.encode(content) == #"{"bases":"ACGT","features":[],"name":"n","originalHeader":"h","topology":"linear"}"#)
        #expect(try AnnotationCoding.encode(content.replacing(notes: .some("x"))).contains(#""notes":"x""#))
    }
}

extension Repository {
    func pragmaValue(_ name: String) throws -> Int { try db.query("PRAGMA \(name)").first?.int(name) ?? -1 }
}
