import Foundation
import Testing
@testable import SeqDeckCore

extension RepositoryTests {
    @Test func backupRestoresWALDataProvenanceTrashAndFolders() async throws {
        let repo = try Repository(url: databaseURL)
        let raw = try SQLite(path: databaseURL.path)
        try raw.execute("PRAGMA wal_autocheckpoint = 0")
        let folder = try await repo.createFolder(name: "Freezer", parentID: nil)
        let source = try file(">alpha header\nACGTN\n>beta\nTTTT\n")
        let ids = try await repo.importFASTA(urls: [source], folderID: folder)
        try await repo.setTrashed(ids: [ids[1]], trashed: true)
        let before = try await repo.record(id: ids[0])
        let backup = try await repo.backup()
        #expect(backup.lastPathComponent.hasPrefix("SeqDeck-backup-"))
        #expect(!FileManager.default.fileExists(atPath: backup.path + "-wal"))
        let snapshot = try SQLite(path: backup.path, mode: .readOnly)
        #expect(try snapshot.query("PRAGMA journal_mode").first?.string("journal_mode") == "delete")
        #expect(try snapshot.query("SELECT count(*) AS n FROM records").first?.int("n") == 2)
        try await repo.renameRecord(id: ids[0], name: "changed")
        try await repo.moveRecords(ids: ids, toFolderID: nil)
        _ = try await repo.importFASTA(urls: [source], folderID: nil)
        let safetyURL = try await repo.restore(from: backup)
        #expect(safetyURL.lastPathComponent.hasPrefix("SeqDeck-before-restore-"))
        let safety = try SQLite(path: safetyURL.path, mode: .readOnly)
        #expect(try safety.query("SELECT count(*) AS n FROM records").first?.int("n") == 4)
        #expect(try safety.query("SELECT name FROM records WHERE id = ?", [.text(ids[0])]).first?.string("name") == "changed")
        raw.close()
        await repo.closeForRelaunch()
        let reopened = try Repository(url: databaseURL)
        let reader = try SQLite(path: databaseURL.path, mode: .readOnly)
        let after = try await reopened.record(id: ids[0])
        #expect(after.summary == before.summary)
        #expect(after.bases == before.bases && after.sha256 == before.sha256 && after.originalHeader == before.originalHeader)
        #expect(try await reopened.records(trash: true).map(\.id) == [ids[1]])
        #expect(try await reopened.folders().map(\.id) == [folder])
        let originalBytes = try reader.query("SELECT original_bytes FROM imports")[0]["original_bytes"]
        if case .blob(let data) = originalBytes { #expect(data == (try Data(contentsOf: source))) }
        else { Issue.record("Missing original bytes") }
        #expect(try await reopened.integrityCheck() == "ok")
    }

    @Test func rejectedBackupsLeaveCurrentRepositoryUntouched() async throws {
        let repo = try Repository(url: databaseURL)
        let ids = try await repo.importFASTA(urls: [file(">keep\nACGT\n")], folderID: nil)
        let before = try await repo.record(id: ids[0])
        let corrupt = try file("corrupt.sqlite", "not a SQLite file")
        let empty = directory.appendingPathComponent("empty.sqlite")
        _ = try SQLite(path: empty.path)
        let newer = try await repo.backup(to: directory.appendingPathComponent("newer.sqlite"))
        try SQLite(path: newer.path, mode: .snapshot).execute("PRAGMA user_version = 99")
        let unrelated = directory.appendingPathComponent("unrelated.sqlite")
        let other = try SQLite(path: unrelated.path)
        try other.execute("CREATE TABLE unrelated (id TEXT)")
        try other.execute("PRAGMA user_version = 1")
        let missing = directory.appendingPathComponent("missing.sqlite")
        for candidate in [corrupt, empty, newer, unrelated, missing, databaseURL] {
            await #expect(throws: (any Error).self) { try await repo.restore(from: candidate) }
            #expect(try await repo.record(id: ids[0]).summary == before.summary)
            #expect(try await repo.record(id: ids[0]).bases == before.bases)
        }
        #expect(!FileManager.default.fileExists(atPath: missing.path))
        #expect(try await repo.integrityCheck() == "ok")
    }

    @Test func rejectDamagedChecksumsReferencesCyclesAndDDL() async throws {
        let repo = try Repository(url: databaseURL)
        let folder = try await repo.createFolder(name: "Keep", parentID: nil)
        let ids = try await repo.importFASTA(urls: [file(">keep\nACGT\n")], folderID: folder)
        let mutations = [
            "UPDATE records SET bases = 'AAAA'",
            "UPDATE imports SET original_bytes = x'41414141'",
            "UPDATE folders SET parent_id = id",
            "UPDATE records SET folder_id = 'missing'",
            "CREATE TRIGGER unwanted AFTER UPDATE ON records BEGIN DELETE FROM records; END",
            "DROP INDEX records_name"
        ]
        for (index, mutation) in mutations.enumerated() {
            let backup = try await repo.backup(to: directory.appendingPathComponent("bad-\(index).sqlite"))
            let candidate = try SQLite(path: backup.path, mode: .snapshot)
            try candidate.execute("PRAGMA foreign_keys = OFF")
            if mutation.hasPrefix("UPDATE imports") {
                // Schema 4 forbids this in SQL; an external tool could drop the guard, damage the
                // bytes and restore the exact guard, so the checksum must still catch it.
                #expect(throws: (any Error).self) { try candidate.execute(mutation) }
                let guardSQL = try #require(candidate.query("SELECT sql FROM sqlite_master WHERE name = 'imports_no_update'").first).string("sql")
                try candidate.execute("DROP TRIGGER imports_no_update")
                try candidate.execute(mutation)
                try candidate.execute(guardSQL)
            } else {
                try candidate.execute(mutation)
            }
            await #expect(throws: (any Error).self) { try await repo.restore(from: backup) }
            #expect(try await repo.record(id: ids[0]).bases == "ACGT")
            #expect(try await repo.folders().first?.parentID == nil)
        }
    }

    @Test func backupDestinationAndSafetyBackupFailuresNeverOverwrite() async throws {
        let backupDirectory = directory.appendingPathComponent("blocked")
        let repo = try Repository(url: databaseURL, backupDirectory: backupDirectory)
        let ids = try await repo.importFASTA(urls: [file(">keep\nACGT\n")], folderID: nil)
        let backup = try await repo.backup(to: directory.appendingPathComponent("manual.sqlite"))
        let bytes = try Data(contentsOf: backup)
        await #expect(throws: (any Error).self) { try await repo.backup(to: backup) }
        #expect(try Data(contentsOf: backup) == bytes)
        try Data("blocks directory creation".utf8).write(to: backupDirectory)
        try await repo.renameRecord(id: ids[0], name: "current")
        await #expect(throws: (any Error).self) { try await repo.restore(from: backup) }
        #expect(try await repo.record(id: ids[0]).summary.name == "current")
        await #expect(throws: (any Error).self) { try await repo.backup(to: self.databaseURL) }
        #expect(try await repo.integrityCheck() == "ok")
    }

    @Test func replacementLockFailureKeepsCurrentAndSafetySnapshot() async throws {
        let repo = try Repository(url: databaseURL)
        let ids = try await repo.importFASTA(urls: [file(">old\nACGT\n")], folderID: nil)
        let backup = try await repo.backup()
        try await repo.renameRecord(id: ids[0], name: "current")
        let blocker = try SQLite(path: databaseURL.path)
        try blocker.execute("BEGIN IMMEDIATE")
        do {
            _ = try await repo.restore(from: backup)
            Issue.record("Restore should fail while another writer owns the lock")
        } catch { #expect(error.localizedDescription.contains("Safety backup")) }
        try blocker.execute("ROLLBACK")
        #expect(try await repo.record(id: ids[0]).summary.name == "current")
        let safety = try FileManager.default.contentsOfDirectory(at: repo.backupDirectory, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.contains("before-restore") }
        #expect(safety.count == 1)
        #expect(try await repo.integrityCheck() == "ok")
    }

    @Test func interruptedSQLiteTransferRollsBackDestinationPages() throws {
        // Test the actual backup primitive's failure after copying has begun,
        // using SQLite's page limit rather than a mock file replacement.
        let source = try SQLite(path: directory.appendingPathComponent("large.sqlite").path, mode: .snapshot)
        try source.execute("CREATE TABLE payload (bytes BLOB)")
        try source.execute("INSERT INTO payload VALUES (zeroblob(2000000))")
        let destination = try SQLite(path: directory.appendingPathComponent("small.sqlite").path)
        try destination.execute("CREATE TABLE sentinel (name TEXT)")
        try destination.execute("INSERT INTO sentinel VALUES ('preserved')")
        try destination.execute("PRAGMA max_page_count = 10")
        #expect(throws: (any Error).self) { try source.copyContents(to: destination) }
        #expect(try destination.query("SELECT name FROM sentinel").first?.string("name") == "preserved")
        #expect(try destination.query("PRAGMA integrity_check").first?.string("integrity_check") == "ok")
    }

    @Test func restoreCanRecoverLogicalDamageWhilePreservingDamagedSafetyCopy() async throws {
        let repo = try Repository(url: databaseURL)
        let ids = try await repo.importFASTA(urls: [file(">keep\nACGT\n")], folderID: nil)
        let backup = try await repo.backup()
        let raw = try SQLite(path: databaseURL.path)
        try raw.execute("UPDATE records SET bases = 'AAAA'")
        let safety = try await repo.restore(from: backup)
        #expect(try await repo.record(id: ids[0]).bases == "ACGT")
        let damaged = try SQLite(path: safety.path, mode: .readOnly)
        #expect(try damaged.query("SELECT bases FROM records").first?.string("bases") == "AAAA")
    }

    @Test func migrationBackupGateAndFailureRollback() async throws {
        let db = try SQLite(path: databaseURL.path)
        try RepositorySchema.createV1(db)
        try db.execute("PRAGMA user_version = 1")
        let backups = directory.appendingPathComponent("migration-backups")
        enum Failure: Error { case injected }
        #expect(throws: (any Error).self) {
            try Migrations.apply(db, current: 1, target: 2, upgrade: .approved(from: 1), backupDirectory: backups, steps: [2: { connection in
                let snapshots = try FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)
                #expect(snapshots.count == 1)
                try connection.execute("CREATE TABLE temporary_migration (id TEXT)")
                throw Failure.injected
            }])
        }
        #expect(try db.query("PRAGMA user_version").first?.int("user_version") == 1)
        #expect(try db.query("SELECT name FROM sqlite_master WHERE name = 'temporary_migration'").isEmpty)
        let saved = try FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)[0]
        let copy = try SQLite(path: saved.path, mode: .readOnly)
        try RepositorySnapshots.validate(copy)
        try Migrations.apply(db, current: 1, target: 2, upgrade: .approved(from: 1), backupDirectory: backups, steps: [2: { connection in
            try RepositorySchema.migrateToV2(connection)
        }])
        #expect(try db.query("PRAGMA user_version").first?.int("user_version") == 2)
        #expect(try FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil).count == 2)
    }

    @Test func migrationDoesNotRunIfBackupCannotBeCreated() throws {
        let db = try SQLite(path: databaseURL.path)
        try RepositorySchema.createV1(db)
        try db.execute("PRAGMA user_version = 1")
        let blocked = try file("not-a-directory", "blocked")
        var ran = false
        #expect(throws: (any Error).self) {
            try Migrations.apply(db, current: 1, target: 2, upgrade: .approved(from: 1), backupDirectory: blocked, steps: [2: { _ in ran = true }])
        }
        #expect(!ran)
        #expect(try db.query("PRAGMA user_version").first?.int("user_version") == 1)
    }
}
