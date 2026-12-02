import Foundation
import Testing
@testable import SeqDeckCore

extension RepositoryTests {
    /// Frozen released DDL and synthetic payloads, independent of current migrations.
    func releasedV2(at url: URL) throws {
        let db = try SQLite(path: url.path, mode: .snapshot)
        let sql = try String(contentsOf: fixtureDirectory.appendingPathComponent("released-v2.sql"), encoding: .utf8)
        for statement in sql.components(separatedBy: ";") where !statement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try db.execute(statement)
        }
        try RepositorySnapshots.validate(db)
    }

    @Test func versioningFreshLibraryAndImportedSnapshots() async throws {
        let repo = try Repository(url: databaseURL)
        let db = try SQLite(path: databaseURL.path)
        #expect(try db.query("PRAGMA user_version")[0].int("user_version") == Repository.schemaVersion)
        #expect(try db.query("SELECT * FROM record_versions").isEmpty)
        try RepositorySnapshots.validate(db)
        let folder = try await repo.createFolder(name: "Synthetic folder", parentID: nil)
        let source = genbank("multiple.genbank")
        let ids = try await repo.importSequences(urls: [source], folderID: folder)
        for id in ids {
            let record = try await repo.record(id: id)
            let managed = try await repo.sequenceRecord(id: id)
            let version = try await repo.version(id: record.versionID)
            #expect(managed.id == id && managed.folderID == folder && managed.currentVersionID == version.id)
            #expect(record.summary.currentVersionID == version.id && version.recordID == id)
            #expect(version.number == 1 && version.kind == .imported)
            #expect(version.predecessorID == nil && version.originVersionID == nil)
            #expect(version.content.name == record.summary.name && version.content.bases == record.bases)
            #expect(version.content.originalHeader == record.originalHeader && version.content.topology == record.topology)
            #expect(version.content.metadata == record.metadata && version.content.features == record.features)
            #expect(version.sha256 == record.sha256)
            #expect(try await repo.versionIDs(recordID: id) == [version.id])
            #expect(try await repo.originalSource(recordID: id).bytes == Data(contentsOf: source))
        }
        try RepositorySnapshots.validate(db)
    }

    @Test func frozenHistoricalSchemasMigrateCompleteCurrentStateIncludingTrash() async throws {
        for schema in [1, 2] {
            let url = directory.appendingPathComponent("migrate-v\(schema).sqlite")
            if schema == 1 { try releasedV1(at: url) } else { try releasedV2(at: url) }
            let before = try SQLite(path: url.path)
            let records = try before.query("SELECT * FROM records ORDER BY id")
            let folders = try before.query("SELECT * FROM folders ORDER BY id")
            let imports = try before.query("SELECT * FROM imports ORDER BY id")
            let oldFeatures = schema == 2 ? try before.query("SELECT * FROM features ORDER BY record_id, ordinal") : []
            let oldMetadata = schema == 2 ? try before.query("SELECT * FROM record_metadata ORDER BY record_id") : []
            before.close()
            let repo = try Repository(url: url, upgrade: .approved(from: schema))
            let after = try SQLite(path: url.path)
            #expect(try versioningSQLRows(after.query("SELECT * FROM records ORDER BY id")) == versioningSQLRows(records))
            #expect(try versioningSQLRows(after.query("SELECT * FROM folders ORDER BY id")) == versioningSQLRows(folders))
            #expect(try versioningSQLRows(after.query("SELECT * FROM imports ORDER BY id")) == versioningSQLRows(imports))
            #expect(try versioningSQLRows(after.query("SELECT * FROM features ORDER BY record_id, ordinal")) == versioningSQLRows(oldFeatures))
            #expect(try versioningSQLRows(after.query("SELECT * FROM record_metadata ORDER BY record_id")) == versioningSQLRows(oldMetadata))
            #expect(try after.query("SELECT count(*) AS n FROM record_versions")[0].int("n") == records.count)
            #expect(try after.query("SELECT count(*) AS n FROM record_heads")[0].int("n") == records.count)
            for row in records {
                let id = row.string("id")
                let record = try await repo.record(id: id)
                let managed = try await repo.sequenceRecord(id: id)
                let version = try await repo.version(id: managed.currentVersionID)
                #expect(try await repo.versionIDs(recordID: id) == [version.id])
                #expect(version.kind == .migration && version.number == 1 && version.predecessorID == nil)
                #expect(managed.createdAt == row.string("created_at"))
                #expect(managed.folderID == row.optionalString("folder_id") && managed.deletedAt == row.optionalString("deleted_at"))
                #expect(version.createdAt != managed.createdAt)
                #expect(version.content.name == row.string("name") && version.content.originalHeader == row.string("original_header"))
                #expect(version.content.bases == row.string("bases") && version.sha256 == row.string("sha256"))
                #expect(version.content.features == record.features && version.content.metadata == record.metadata)
                #expect(record.summary.importedAt == row.string("created_at"))
            }
            if schema == 2 {
                let live = try await repo.record(id: "22222222-2222-4222-8222-222222222222")
                #expect(live.features.map(\.id) == ["66666666-6666-4666-8666-666666666666", "77777777-7777-4777-8777-777777777777"])
                #expect(live.features.map(\.ordinal) == [0, 1] && live.metadata?.version == "SYNTHETIC001.1")
                #expect(try await repo.records(trash: true).map(\.id) == ["55555555-5555-4555-8555-555555555555"])
                #expect(try await repo.record(id: "55555555-5555-4555-8555-555555555555").features.first?.id == "88888888-8888-4888-8888-888888888888")
            }
            let backups = try FileManager.default.contentsOfDirectory(at: repo.backupDirectory, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.contains("pre-migration-v\(schema)") }
            #expect(backups.count == 1)
            let backup = try SQLite(path: try #require(backups.first).path, mode: .readOnly)
            #expect(try backup.query("PRAGMA user_version")[0].int("user_version") == schema)
            #expect(try versioningSQLRows(backup.query("SELECT * FROM records ORDER BY id")) == versioningSQLRows(records))
            try RepositorySnapshots.validate(backup)
            try RepositorySnapshots.validate(after)
            after.close()
            await repo.closeForRelaunch()
            _ = try Repository(url: url)
            #expect(try SQLite(path: url.path, mode: .readOnly).query("SELECT count(*) AS n FROM record_versions")[0].int("n") == records.count)
        }
    }

    @Test func committedContentAppendsWhileOrganizationAndTrashKeepVersion() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await repo.importSequences(urls: [genbank()], folderID: nil)[0]
        let initial = try await repo.record(id: id)
        let baseline = try await repo.version(id: initial.versionID)
        let folder = try await repo.createFolder(name: "Move destination", parentID: nil)
        try await repo.moveRecords(ids: [id], toFolderID: folder)
        try await repo.renameFolder(id: folder, name: "Renamed folder")
        try await repo.setTrashed(ids: [id], trashed: true)
        #expect(try await repo.sequenceRecord(id: id).currentVersionID == baseline.id)
        try await repo.setTrashed(ids: [id], trashed: false)
        #expect(try await repo.versionIDs(recordID: id) == [baseline.id])
        try await repo.renameRecord(id: id, name: "Renamed synthetic plasmid", expectedCurrentVersionID: baseline.id)
        let renamed = try await repo.record(id: id)
        let renameVersion = try await repo.version(id: renamed.versionID)
        #expect(renamed.id == id && renamed.summary.folderID == folder)
        #expect(renameVersion.kind == .rename && renameVersion.number == 2 && renameVersion.predecessorID == baseline.id)
        #expect(renameVersion.sha256 == baseline.sha256 && renameVersion.contentSHA256 != baseline.contentSHA256)
        #expect(renameVersion.content.features == baseline.content.features && renameVersion.content.metadata == baseline.content.metadata)
        // A committed no-op does not create a new history entry.
        try await repo.renameRecord(id: id, name: renamed.summary.name, expectedCurrentVersionID: renamed.versionID)
        #expect(try await repo.versionIDs(recordID: id).count == 2)
        let feature = try #require(renamed.features.first)
        _ = try await repo.saveAnnotation(baseline: repo.annotationSnapshot(recordID: id), featureID: feature.id,
                                          edit: AnnotationEdit(type: feature.type, label: "Edited synthetic annotation"))
        let edited = try await repo.record(id: id)
        let annotationVersion = try await repo.version(id: edited.versionID)
        #expect(edited.id == id && annotationVersion.kind == .annotation && annotationVersion.number == 3)
        #expect(annotationVersion.predecessorID == renameVersion.id && annotationVersion.sha256 == baseline.sha256)
        #expect(edited.features.first?.id == feature.id)
        #expect(annotationVersion.content.features.first?.label == "Edited synthetic annotation")
        _ = try await repo.saveAnnotation(baseline: repo.annotationSnapshot(recordID: id), featureID: feature.id,
                                          edit: AnnotationEdit(type: feature.type, label: "Edited synthetic annotation"))
        #expect(try await repo.versionIDs(recordID: id).count == 3)
        #expect(try await repo.version(id: baseline.id) == baseline)
        #expect(try await repo.version(id: renameVersion.id) == renameVersion)
        let db = try SQLite(path: databaseURL.path)
        #expect(try db.query("SELECT count(*) AS n FROM version_features WHERE feature_id = ?", [.text(feature.id)])[0].int("n") == 3)
        try RepositorySnapshots.validate(db)
    }

    @Test func staleRenameAndAnnotationBaselinesCannotOverwriteNewVersions() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await repo.importFASTA(urls: [file(">Synthetic record\nACGTACGT\n")], folderID: nil)[0]
        let old = try await repo.annotationSnapshot(recordID: id)
        // A rename changes no feature or DNA checksum, but invalidates the exact version baseline.
        let other = try Repository.legacyWriter(at: databaseURL)
        try await other.renameRecord(id: id, name: "External committed name", expectedCurrentVersionID: old.record.versionID)
        await #expect(throws: (any Error).self) {
            try await repo.renameRecord(id: id, name: "Stale name", expectedCurrentVersionID: old.record.versionID)
        }
        await #expect(throws: (any Error).self) {
            _ = try await repo.saveAnnotation(baseline: old, featureID: nil,
                                              edit: AnnotationEdit(type: "gene", label: "Stale annotation", locationText: "1..4"))
        }
        #expect(try await repo.record(id: id).summary.name == "External committed name")
        #expect(try await repo.record(id: id).features.isEmpty)
        #expect(try await repo.versionIDs(recordID: id).count == 2)
        #expect(try await repo.integrityCheck() == "ok")
    }

    @Test func restoringHistoricalContentAppendsAndRejectsForeignOrStaleSources() async throws {
        let repo = try Repository(url: databaseURL)
        let ids = try await repo.importSequences(urls: [genbank("multiple.genbank")], folderID: nil)
        let original = try await repo.version(id: repo.record(id: ids[0]).versionID)
        try await repo.renameRecord(id: ids[0], name: "Second version")
        let second = try await repo.record(id: ids[0])
        let restoredID = try await repo.restoreVersion(recordID: ids[0], versionID: original.id, expectedCurrentVersionID: second.versionID)
        let restored = try await repo.version(id: restoredID)
        #expect(restored.kind == .restore && restored.number == 3 && restored.originVersionID == original.id)
        #expect(restored.predecessorID == second.versionID && restored.content == original.content)
        #expect(restored.contentSHA256 == original.contentSHA256 && restored.id != original.id)
        #expect(try await repo.versionIDs(recordID: ids[0]) == [original.id, second.versionID, restored.id])
        #expect(try await repo.record(id: ids[0]).versionID == restored.id)
        let foreignVersion = try await repo.record(id: ids[1]).versionID
        await #expect(throws: (any Error).self) {
            _ = try await repo.restoreVersion(recordID: ids[0], versionID: foreignVersion, expectedCurrentVersionID: restored.id)
        }
        await #expect(throws: (any Error).self) {
            _ = try await repo.restoreVersion(recordID: ids[0], versionID: original.id, expectedCurrentVersionID: second.versionID)
        }
        #expect(try await repo.versionIDs(recordID: ids[0]).count == 3)
        try RepositorySnapshots.validate(SQLite(path: databaseURL.path))
    }

    @Test func failedVersionPublishRollsBackSnapshotsProjectionAndAnnotationUndo() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await repo.importFASTA(urls: [file(">Atomic synthetic record\nACGTACGT\n")], folderID: nil)[0]
        let original = try await repo.record(id: id)
        _ = try await repo.saveAnnotation(baseline: repo.annotationSnapshot(recordID: id), featureID: nil,
                                          edit: AnnotationEdit(type: "gene", label: "Saved annotation", locationText: "1..4"))
        let saved = try await repo.record(id: id)
        let idsBefore = try await repo.versionIDs(recordID: id)
        let undoBefore = try await repo.annotationUndoState(recordID: id)
        try await repo.installVersionPublishFailure()
        await #expect(throws: (any Error).self) { try await repo.renameRecord(id: id, name: "Rejected name") }
        await #expect(throws: (any Error).self) {
            _ = try await repo.saveAnnotation(baseline: repo.annotationSnapshot(recordID: id), featureID: nil,
                                              edit: AnnotationEdit(type: "gene", label: "Rejected annotation", locationText: "5..8"))
        }
        await #expect(throws: (any Error).self) { try await repo.undoAnnotation(recordID: id) }
        #expect(try await repo.record(id: id).summary == saved.summary)
        #expect(try await repo.record(id: id).features == saved.features)
        #expect(try await repo.versionIDs(recordID: id) == idsBefore)
        #expect(try await repo.annotationUndoState(recordID: id).undo == undoBefore.undo)
        try await repo.removeVersionPublishFailure()
        try await repo.undoAnnotation(recordID: id)
        let undone = try await repo.record(id: id)
        #expect(undone.features == original.features)
        #expect(try await repo.version(id: undone.versionID).kind == .undo)
        try await repo.undoAnnotation(recordID: id, redo: true)
        let redone = try await repo.record(id: id)
        #expect(redone.features == saved.features)
        #expect(try await repo.version(id: redone.versionID).kind == .redo)
        let versions = try await repo.versionIDs(recordID: id)
        for (index, versionID) in versions.enumerated() {
            let version = try await repo.version(id: versionID)
            #expect(version.number == index + 1)
            #expect(version.predecessorID == (index == 0 ? nil : versions[index - 1]))
        }
        #expect(try await repo.version(id: saved.versionID).content.features == saved.features)
        try RepositorySnapshots.validate(SQLite(path: databaseURL.path))
    }

    @Test func schemaPreventsCrossRecordHeadsRewindsAndHistoricalPayloadMutation() async throws {
        let repo = try Repository(url: databaseURL)
        let ids = try await repo.importSequences(urls: [genbank("multiple.genbank")], folderID: nil)
        let first = try await repo.record(id: ids[0])
        let second = try await repo.record(id: ids[1])
        let db = try SQLite(path: databaseURL.path)
        #expect(throws: (any Error).self) {
            try db.execute("UPDATE record_heads SET current_version_id = ? WHERE record_id = ?", [.text(second.versionID), .text(first.id)])
        }
        for sql in ["INSERT OR REPLACE INTO record_versions SELECT * FROM record_versions WHERE id = ?",
                    "INSERT OR REPLACE INTO version_features SELECT * FROM version_features WHERE version_id = ? LIMIT 1",
                    "UPDATE record_versions SET name = 'tampered' WHERE id = ?",
                    "DELETE FROM record_versions WHERE id = ?",
                    "UPDATE version_features SET label = 'tampered' WHERE version_id = ?",
                    "DELETE FROM version_features WHERE version_id = ?",
                    "INSERT INTO version_features SELECT version_id, ?, ordinal + 100, label, search_names, feature_json, sha256 FROM version_features WHERE version_id = ? LIMIT 1"] {
            let parameters: [SQLValue] = sql.hasPrefix("INSERT INTO version_features") ? [.text(UUID().uuidString), .text(first.versionID)] : [.text(first.versionID)]
            #expect(throws: (any Error).self) { try db.execute(sql, parameters) }
        }
        try await repo.renameRecord(id: first.id, name: "Second committed state")
        #expect(throws: (any Error).self) {
            try db.execute("UPDATE record_heads SET current_version_id = ? WHERE record_id = ?", [.text(first.versionID), .text(first.id)])
        }
        #expect(throws: (any Error).self) { try db.execute("DELETE FROM record_heads WHERE record_id = ?", [.text(first.id)]) }
        #expect(throws: (any Error).self) { try db.execute("DELETE FROM records WHERE id = ?", [.text(first.id)]) }
        #expect(throws: (any Error).self) {
            try db.execute("""
                INSERT INTO record_versions
                SELECT ?, record_id, 100, id, NULL, created_at, 'rename', name, original_header,
                       bases, length, sha256, topology, metadata_json, metadata_sha256, content_sha256, notes
                FROM record_versions WHERE id = ?
                """, [.text(UUID().uuidString), .text(first.versionID)])
        }
        #expect(try await repo.version(id: first.versionID).content.features == first.features)
        #expect(try await repo.versionIDs(recordID: first.id).count == 2)
        try RepositorySnapshots.validate(db)
    }

    @Test func validatorsRejectMalformedHistoryOwnershipProjectionAndMissingGuards() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await repo.importFASTA(urls: [file(">Synthetic validation record\nACGT\n")], folderID: nil)[0]
        let current = try await repo.record(id: id)
        for scenario in 0..<8 {
            let backup = try await repo.backup(to: directory.appendingPathComponent("invalid-version-\(scenario).sqlite"))
            let db = try SQLite(path: backup.path, mode: .snapshot)
            let newID = UUID().uuidString
            switch scenario {
            case 0:
                // Foreign keys may be bypassed by external tools; validation must still detect them.
                try db.execute("PRAGMA foreign_keys = OFF")
                try db.execute("""
                    INSERT INTO record_versions
                    SELECT ?, ?, 1, NULL, NULL, created_at, 'import', name, original_header,
                           bases, length, sha256, topology, metadata_json, metadata_sha256, content_sha256, notes
                    FROM record_versions WHERE id = ?
                    """, [.text(newID), .text(UUID().uuidString), .text(current.versionID)])
            case 1:
                // A complete append without publishing its head is an invalid managed history.
                try db.execute("""
                    INSERT INTO record_versions
                    SELECT ?, record_id, 2, id, NULL, created_at, 'rename', name, original_header,
                           bases, length, sha256, topology, metadata_json, metadata_sha256, content_sha256, notes
                    FROM record_versions WHERE id = ?
                    """, [.text(newID), .text(current.versionID)])
            case 2:
                // Preserve all SQL guards while appending a payload with a false full-content checksum.
                try db.execute("""
                    INSERT INTO record_versions
                    SELECT ?, record_id, 2, id, NULL, created_at, 'rename', name, original_header,
                           bases, length, sha256, topology, metadata_json, metadata_sha256, 'invalid content checksum', notes
                    FROM record_versions WHERE id = ?
                    """, [.text(newID), .text(current.versionID)])
                try db.execute("UPDATE record_heads SET current_version_id = ? WHERE record_id = ?", [.text(newID), .text(id)])
            case 3:
                try db.execute("UPDATE records SET name = 'Unsynchronized compatibility projection'")
            case 4:
                try db.execute("""
                    INSERT INTO records SELECT ?, folder_id, import_id, name, original_header,
                        bases, length, sha256, topology, created_at, deleted_at FROM records WHERE id = ?
                    """, [.text(newID), .text(id)])
            case 5:
                // Explicitly test missing guard DDL.
                try db.execute("DROP TRIGGER record_versions_no_update")
            default:
                // Simulate external logical damage, then restore exact production DDL before
                // validation. This tests history validation rather than missing-trigger detection.
                let guardSQL = try #require(db.query("SELECT sql FROM sqlite_master WHERE name = 'record_versions_append'").first).string("sql")
                try db.transaction {
                    try db.execute("DROP TRIGGER record_versions_append")
                    if scenario == 7 {
                        try db.execute("""
                            INSERT INTO record_versions
                            SELECT ?, record_id, 2, id, NULL, created_at, 'rename', name, original_header,
                                   bases, length, sha256, topology, metadata_json, metadata_sha256, content_sha256, notes
                            FROM record_versions WHERE id = ?
                            """, [.text(UUID().uuidString), .text(current.versionID)])
                    }
                    // Scenario 6 skips number 2; scenario 7 gives number 3 the wrong predecessor.
                    try db.execute("""
                        INSERT INTO record_versions
                        SELECT ?, record_id, 3, id, NULL, created_at, 'rename', name, original_header,
                               bases, length, sha256, topology, metadata_json, metadata_sha256, content_sha256, notes
                        FROM record_versions WHERE id = ?
                        """, [.text(newID), .text(current.versionID)])
                    try db.execute(guardSQL)
                    try db.execute("UPDATE record_heads SET current_version_id = ? WHERE record_id = ?", [.text(newID), .text(id)])
                }
            }
            #expect(throws: (any Error).self) { try RepositorySnapshots.validate(db) }
            await #expect(throws: (any Error).self) { try await repo.restore(from: backup) }
            #expect(try await repo.record(id: id).versionID == current.versionID)
            #expect(try await repo.versionIDs(recordID: id) == [current.versionID])
        }
        #expect(try await repo.integrityCheck() == "ok")
    }

    @Test func partialBackfillAndInvalidPostMigrationValidationRollBackAtomically() throws {
        for invalidValidation in [false, true] {
            let url = directory.appendingPathComponent("rollback-\(invalidValidation).sqlite")
            try releasedV2(at: url)
            let db = try SQLite(path: url.path)
            let before = try db.query("SELECT * FROM records ORDER BY id")
            let backups = directory.appendingPathComponent("rollback-backups-\(invalidValidation)")
            enum InjectedFailure: Error { case afterFirstBaseline }
            #expect(throws: (any Error).self) {
                try Migrations.apply(db, current: 2, target: 3, upgrade: .approved(from: 2), backupDirectory: backups, steps: [3: { connection in
                    if invalidValidation {
                        try RepositorySchema.migrateToV3(connection)
                        // Validation failure after actual complete backfill must roll back the whole upgrade.
                        try connection.execute("UPDATE records SET name = 'Invalid projection after backfill'")
                    } else {
                        try RepositorySchema.createV3(connection)
                        let recordID = try #require(connection.query("SELECT id FROM records ORDER BY id LIMIT 1").first).string("id")
                        let content = try VersionStorage.projectedContent(connection, recordID: recordID)
                        let version = try VersionStorage.insert(connection, recordID: recordID, number: 1, predecessorID: nil,
                                                                originVersionID: nil, kind: .migration, createdAt: Repository.now(), content: content)
                        try connection.execute("INSERT INTO record_heads VALUES (?, ?)", [.text(recordID), .text(version.id)])
                        #expect(try connection.query("SELECT count(*) AS n FROM record_versions")[0].int("n") == 1)
                        throw InjectedFailure.afterFirstBaseline
                    }
                }])
            }
            #expect(try db.query("PRAGMA user_version")[0].int("user_version") == 2)
            #expect(try versioningSQLRows(db.query("SELECT * FROM records ORDER BY id")) == versioningSQLRows(before))
            #expect(try db.query("SELECT name FROM sqlite_master WHERE name IN ('record_versions','version_features','record_heads')").isEmpty)
            try RepositorySnapshots.validate(db)
            let snapshots = try FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)
            #expect(snapshots.count == 1)
            let snapshot = try SQLite(path: try #require(snapshots.first).path, mode: .readOnly)
            #expect(try snapshot.query("PRAGMA user_version")[0].int("user_version") == 2)
            #expect(try versioningSQLRows(snapshot.query("SELECT * FROM records ORDER BY id")) == versioningSQLRows(before))
            try RepositorySnapshots.validate(snapshot)
        }
    }

    @Test func blockedSafetyBackupPreventsVersionBackfill() throws {
        try releasedV2(at: databaseURL)
        let db = try SQLite(path: databaseURL.path)
        let blocked = try file("blocked-versioning-backups", "Synthetic blocking file")
        #expect(throws: (any Error).self) { try Repository(url: self.databaseURL, backupDirectory: blocked, upgrade: .approved(from: 2)) }
        #expect(try db.query("PRAGMA user_version")[0].int("user_version") == 2)
        #expect(try db.query("SELECT name FROM sqlite_master WHERE name = 'record_versions'").isEmpty)
        #expect(try db.query("SELECT count(*) AS n FROM records")[0].int("n") == 2)
        try RepositorySnapshots.validate(db)
    }

    @Test func olderBackupRecoveryPrivatelyUpgradesWithoutChangingSource() async throws {
        for schema in [1, 2] {
            let old = directory.appendingPathComponent("old-v\(schema).sqlite")
            if schema == 1 { try releasedV1(at: old) } else { try releasedV2(at: old) }
            let bytes = try Data(contentsOf: old)
            let active = directory.appendingPathComponent("active-v\(schema).sqlite")
            let repo = try Repository(url: active)
            _ = try await repo.importFASTA(urls: [file(">Current synthetic record\nTTTT\n")], folderID: nil)
            let safety = try await repo.restore(from: old)
            #expect(try Data(contentsOf: old) == bytes)
            let historical = try await repo.record(id: "22222222-2222-4222-8222-222222222222")
            #expect(try await repo.version(id: historical.versionID).kind == .migration)
            #expect(try await repo.versionIDs(recordID: historical.id).count == 1)
            #expect(try SQLite(path: active.path).query("PRAGMA user_version")[0].int("user_version") == Repository.schemaVersion)
            try RepositorySnapshots.validate(SQLite(path: safety.path, mode: .readOnly))
            if schema == 2 {
                #expect(historical.features.count == 2 && historical.metadata?.accession == "SYNTHETIC001")
                #expect(try await repo.records(trash: true).count == 1)
            }
            let damaged = try file("unopened-v\(schema).sqlite", "Synthetic damaged database")
            let (recovered, _) = try Repository.recoverUnopened(at: damaged, from: old)
            #expect(try await recovered.record(id: historical.id).bases == historical.bases)
            #expect(try await recovered.versionIDs(recordID: historical.id).count == 1)
            #expect(try Data(contentsOf: old) == bytes)
            try RepositorySnapshots.validate(SQLite(path: damaged.path))
        }
    }

    @Test func trashRenameAndUndoAfterRenamePreserveCommittedName() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await repo.importFASTA(urls: [file(">Synthetic undo record\nACGTACGT\n")], folderID: nil)[0]
        _ = try await repo.saveAnnotation(baseline: repo.annotationSnapshot(recordID: id), featureID: nil,
                                          edit: AnnotationEdit(type: "gene", label: "Synthetic marker", locationText: "1..4"))
        try await repo.renameRecord(id: id, name: "Name retained through undo")
        try await repo.undoAnnotation(recordID: id)
        let undone = try await repo.record(id: id)
        #expect(undone.features.isEmpty && undone.summary.name == "Name retained through undo")
        #expect(try await repo.version(id: undone.versionID).kind == .undo)
        try await repo.undoAnnotation(recordID: id, redo: true)
        #expect(try await repo.record(id: id).summary.name == "Name retained through undo")
        let beforeTrash = try await repo.versionIDs(recordID: id)
        try await repo.setTrashed(ids: [id], trashed: true)
        let trashState = try await repo.sequenceRecord(id: id)
        #expect(try await repo.versionIDs(recordID: id) == beforeTrash)
        try await repo.renameRecord(id: id, name: "Renamed in Trash", expectedCurrentVersionID: trashState.currentVersionID)
        let renamed = try await repo.sequenceRecord(id: id)
        #expect(renamed.id == id && renamed.deletedAt == trashState.deletedAt)
        #expect(try await repo.versionIDs(recordID: id).count == beforeTrash.count + 1)
        #expect(try await repo.version(id: renamed.currentVersionID).kind == .rename)
        #expect(try await repo.record(id: id).summary.name == "Renamed in Trash")
        await #expect(throws: (any Error).self) {
            _ = try await repo.restoreVersion(recordID: id, versionID: beforeTrash[0], expectedCurrentVersionID: renamed.currentVersionID)
        }
        try await repo.setTrashed(ids: [id], trashed: false)
        #expect(try await repo.sequenceRecord(id: id).currentVersionID == renamed.currentVersionID)
        try RepositorySnapshots.validate(SQLite(path: databaseURL.path))
    }

    @Test func deferredCommitFailureRollsBackVersionAndSessionHistory() async throws {
        let repo = try Repository(url: databaseURL)
        let id = try await repo.importFASTA(urls: [file(">Synthetic deferred failure\nACGTACGT\n")], folderID: nil)[0]
        _ = try await repo.saveAnnotation(baseline: repo.annotationSnapshot(recordID: id), featureID: nil,
                                          edit: AnnotationEdit(type: "gene", label: "Committed marker", locationText: "1..4"))
        let before = try await repo.record(id: id)
        let versions = try await repo.versionIDs(recordID: id)
        let undo = try await repo.annotationUndoState(recordID: id)
        try await repo.installDeferredVersionCommitFailure()
        await #expect(throws: (any Error).self) { try await repo.renameRecord(id: id, name: "Failed deferred rename") }
        await #expect(throws: (any Error).self) {
            _ = try await repo.saveAnnotation(baseline: repo.annotationSnapshot(recordID: id), featureID: nil,
                                              edit: AnnotationEdit(type: "gene", label: "Failed deferred marker", locationText: "5..8"))
        }
        await #expect(throws: (any Error).self) { try await repo.undoAnnotation(recordID: id) }
        #expect(try await repo.versionIDs(recordID: id) == versions)
        #expect(try await repo.record(id: id).summary == before.summary)
        #expect(try await repo.record(id: id).features == before.features)
        #expect(try await repo.annotationUndoState(recordID: id).undo == undo.undo)
        try await repo.removeDeferredVersionCommitFailure()
        // Successful subsequent undo demonstrates that the failed COMMIT did not consume it.
        try await repo.undoAnnotation(recordID: id)
        #expect(try await repo.record(id: id).features.isEmpty)
        #expect(try await repo.versionIDs(recordID: id).count == versions.count + 1)
        #expect(try SQLite(path: databaseURL.path).query("PRAGMA foreign_key_check").isEmpty)
        try RepositorySnapshots.validate(SQLite(path: databaseURL.path))
    }

}

/// Exact SQL row comparison without adding conformance to production SQLValue.
private func versioningSQLRows(_ rows: [[String: SQLValue]]) -> [[String: String]] {
    rows.map { row in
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

extension Repository {
    /// TEMP triggers affect only this test connection and do not alter supported DDL.
    func installVersionPublishFailure() throws {
        try db.execute("CREATE TEMP TRIGGER fail_version_publish BEFORE UPDATE ON record_heads BEGIN SELECT RAISE(ABORT, 'Synthetic publish failure'); END")
    }
    func removeVersionPublishFailure() throws { try db.execute("DROP TRIGGER fail_version_publish") }
    func installDeferredVersionCommitFailure() throws {
        try db.execute("""
            CREATE TEMP TRIGGER fail_version_commit AFTER UPDATE ON record_heads BEGIN
                INSERT INTO version_features VALUES ('99999999-9999-4999-8999-999999999999',
                    'AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA', 0, 'synthetic', 'synthetic', '{}', 'synthetic');
            END
            """)
    }
    func removeDeferredVersionCommitFailure() throws { try db.execute("DROP TRIGGER fail_version_commit") }
}
