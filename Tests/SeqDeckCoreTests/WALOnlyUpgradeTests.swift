import Foundation
import Testing
import CSQLite
@testable import SeqDeckCore

/// A pre-v3 library whose whole content lives in an un-checkpointed WAL (the daily
/// library's shape): the main file holds only a header page with user_version 0.
extension RepositoryTests {
    /// Writes the frozen released v2 fixture (plus `extra` SQL) through a WAL connection in a
    /// separate process that never checkpoints, so the main file stays a bare header.
    func walOnlyReleasedV2(at url: URL, extra: String = "") throws {
        let sql = try String(contentsOf: fixtureDirectory.appendingPathComponent("released-v2.sql"), encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = ["-bail", url.path]
        let input = Pipe()
        process.standardInput = input
        try process.run()
        input.fileHandleForWriting.write(Data((".dbconfig no_ckpt_on_close on\nPRAGMA journal_mode = WAL;\nPRAGMA wal_autocheckpoint = 0;\n" + sql + "\n" + extra + "\n").utf8))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    /// Reads only the main file, as a file copy or `immutable=1` would.
    func mainFileOnlyUserVersion(_ url: URL) throws -> (Int, Int) {
        let copy = directory.appendingPathComponent("main-only-\(UUID().uuidString).sqlite")
        try FileManager.default.copyItem(at: url, to: copy)
        let db = try SQLite(path: "file:\(copy.path)?immutable=1", mode: .readOnly)
        return (try pragma(db, "user_version"), try db.query("SELECT count(*) AS n FROM sqlite_master")[0].int("n"))
    }

    @Test func walOnlyReleasedV2UpgradesToV4WithBackupHoldingWALContent() async throws {
        for keepSHM in [true, false] {
            let dir = directory.appendingPathComponent("walonly-\(keepSHM)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("repository.sqlite")
            try walOnlyReleasedV2(at: url)
            #expect(FileManager.default.fileExists(atPath: url.path + "-wal"))
            if !keepSHM { try? FileManager.default.removeItem(atPath: url.path + "-shm") }
            #expect(try mainFileOnlyUserVersion(url) == (0, 0), "fixture is WAL-only")
            let expected: [String: [[String: String]]] = try {
                let reader = try SQLite(path: url.path, mode: .readOnly)
                var rows = [String: [[String: String]]]()
                for (table, order) in contentTables(2) { rows[table] = try textRows(reader, "SELECT * FROM \(table) ORDER BY \(order)") }
                #expect(try pragma(reader, "user_version") == 2)
                return rows
            }()
            #expect(expected["records"]?.isEmpty == false)
            let repo = try Repository(url: url, upgrade: .approved(from: 2))
            let after = try SQLite(path: url.path, mode: .readOnly)
            #expect(try pragma(after, "user_version") == 4)
            for (table, order) in contentTables(2) {
                #expect(try textRows(after, "SELECT * FROM \(table) ORDER BY \(order)") == expected[table], "table \(table)")
            }
            for row in expected["records"] ?? [] {
                let id = String(try #require(row["id"]).dropFirst(5))
                #expect(try await repo.versionIDs(recordID: id).count == 1)
            }
            let backups = try FileManager.default.contentsOfDirectory(at: repo.backupDirectory, includingPropertiesForKeys: nil)
            #expect(backups.map(\.lastPathComponent).filter { $0.contains("pre-migration-v2") }.count == 1)
            #expect(backups.count == 1, "\(backups.map(\.lastPathComponent))")
            let backupURL = try #require(backups.first)
            #expect(!FileManager.default.fileExists(atPath: backupURL.path + "-wal"))
            #expect(try mainFileOnlyUserVersion(backupURL).0 == 2, "backup is standalone and holds the WAL content")
            let backup = try SQLite(path: backupURL.path, mode: .readOnly)
            #expect(try backup.query("PRAGMA journal_mode")[0].string("journal_mode") == "delete")
            for (table, order) in contentTables(2) {
                #expect(try textRows(backup, "SELECT * FROM \(table) ORDER BY \(order)") == expected[table], "backup \(table)")
            }
            try RepositorySnapshots.validate(backup)
        }
    }

    @Test func walOnlyReleasedV2FailuresLeaveTheOriginalReadable() async throws {
        enum Injected: Error { case failure }
        // Blocked backup directory: nothing migrates, content is still v2.
        let url = databaseURL
        try walOnlyReleasedV2(at: url)
        let expected = try textRows(SQLite(path: url.path, mode: .readOnly), "SELECT * FROM records ORDER BY id")
        let schema = try storedSchema(SQLite(path: url.path, mode: .readOnly))
        let blocked = try file("blocked", "file in the way")
        #expect(throws: (any Error).self) { try Repository(url: url, backupDirectory: blocked, upgrade: .approved(from: 2)) }
        var check = try SQLite(path: url.path, mode: .readOnly)
        #expect(try pragma(check, "user_version") == 2)
        #expect(try textRows(check, "SELECT * FROM records ORDER BY id") == expected)
        // A step that fails midway rolls back; the pre-migration copy remains.
        let connection = try SQLite(path: url.path, mode: .snapshot)
        let backups = directory.appendingPathComponent("midway-backups")
        #expect(throws: (any Error).self) {
            try Migrations.apply(connection, current: 2, target: 4, upgrade: .approved(from: 2), backupDirectory: backups, steps: [
                3: RepositorySchema.migrations[3]!,
                4: { db in try RepositorySchema.migrateToV4(db, checkpoint: { if $0 == .renamed { throw Injected.failure } }) }
            ])
        }
        check = try SQLite(path: url.path, mode: .readOnly)
        #expect(try pragma(check, "user_version") == 2 && pragma(connection, "foreign_keys") == 1)
        #expect(try textRows(check, "SELECT * FROM records ORDER BY id") == expected)
        #expect(try storedSchema(check) == schema)
        let saved = try FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)
        #expect(saved.count == 1)
        #expect(try textRows(SQLite(path: try #require(saved.first).path, mode: .readOnly), "SELECT * FROM records ORDER BY id") == expected)
        check.close()
        connection.close()
        // Then the normal open upgrades it.
        _ = try Repository(url: url, upgrade: .approved(from: 2))
        #expect(try pragma(SQLite(path: url.path, mode: .readOnly), "user_version") == 4)
        // A newer schema held only in the WAL is refused and not reset.
        let newer = directory.appendingPathComponent("newer.sqlite")
        try walOnlyReleasedV2(at: newer, extra: "PRAGMA user_version = 5;")
        #expect(try mainFileOnlyUserVersion(newer).0 == 0)
        #expect(throws: (any Error).self) { try Repository(url: newer) }
        check = try SQLite(path: newer.path, mode: .readOnly)
        #expect(try pragma(check, "user_version") == 5)
        #expect(try textRows(check, "SELECT * FROM records ORDER BY id") == expected)
    }

    /// `SEQDECK_WAL_FIXTURE` names a directory written by the real pre-v3 build. The fixture is
    /// not in the repository, so without it the two tests that read it are reported as skipped
    /// rather than passing without checking anything. They only copy from it.
    static let realPreV3Fixture = ProcessInfo.processInfo.environment["SEQDECK_WAL_FIXTURE"].flatMap { $0.isEmpty ? nil : $0 }

    /// Opens a WAL-only library built by the real pre-v3 build (`SEQDECK_WAL_FIXTURE`
    /// names a directory holding repository.sqlite[-wal,-shm] and expected.json).
    @Test(.enabled(if: realPreV3Fixture != nil, "Set SEQDECK_WAL_FIXTURE to a library written by the real pre-v3 build"))
    func realPreV3BuildWALOnlyLibraryUpgrades() async throws {
        let source = try #require(Self.realPreV3Fixture)
        for keepSHM in [true, false] {
            let dir = directory.appendingPathComponent("real-\(keepSHM)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for name in ["repository.sqlite", "repository.sqlite-wal"] + (keepSHM ? ["repository.sqlite-shm"] : []) {
                try FileManager.default.copyItem(atPath: source + "/" + name, toPath: dir.path + "/" + name)
            }
            let url = dir.appendingPathComponent("repository.sqlite")
            #expect(try mainFileOnlyUserVersion(url) == (0, 0))
            let expected = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: source + "/expected.json"))) as! [String: [[String: String]]]
            let repo = try Repository(url: url, upgrade: .approved(from: 2))
            let after = try SQLite(path: url.path, mode: .readOnly)
            #expect(try pragma(after, "user_version") == 4)
            #expect(try after.query("PRAGMA integrity_check")[0].string("integrity_check") == "ok")
            #expect(try after.query("PRAGMA foreign_key_check").isEmpty)
            for (table, order) in contentTables(2) {
                #expect(try textRows(after, "SELECT * FROM \(table) ORDER BY \(order)") == expected[table], "table \(table)")
            }
            for row in expected["records"] ?? [] {
                let id = String(row["id"]!.dropFirst(5))
                let record = try await repo.record(id: id)
                #expect("text:" + record.bases == row["bases"])
                #expect(try await repo.versionIDs(recordID: id).count == 1)
            }
            let backups = try FileManager.default.contentsOfDirectory(at: repo.backupDirectory, includingPropertiesForKeys: nil)
            #expect(backups.count == 1 && backups[0].lastPathComponent.contains("pre-migration-v2"))
            #expect(try mainFileOnlyUserVersion(backups[0]).0 == 2)
            let backup = try SQLite(path: backups[0].path, mode: .readOnly)
            for (table, order) in contentTables(2) {
                #expect(try textRows(backup, "SELECT * FROM \(table) ORDER BY \(order)") == expected[table], "backup \(table)")
            }
            try RepositorySnapshots.validate(backup)
            // A full backup and restore round trip of the upgraded library keeps everything.
            let manual = try await repo.backup()
            try RepositorySnapshots.validate(SQLite(path: manual.path, mode: .readOnly))
            let safety = try await repo.restore(from: backups[0])
            #expect(try textRows(SQLite(path: url.path, mode: .readOnly), "SELECT * FROM records ORDER BY id") == expected["records"])
            #expect(try textRows(SQLite(path: safety.path, mode: .readOnly), "SELECT * FROM records ORDER BY id") == expected["records"])
            print("REAL-FIXTURE keepSHM=\(keepSHM) records=\(expected["records"]!.count) features=\(expected["features"]!.count) backups=\(backups.map(\.lastPathComponent))")
        }
    }

    /// A "Back Up Repository…" file written by the real pre-v3 build (`oldapp-backup.sqlite` in
    /// `SEQDECK_WAL_FIXTURE`): Verify Backup, full restore, selective restore and Recovery Mode
    /// all read it, and none of them writes beside it.
    @Test(.enabled(if: realPreV3Fixture.map { FileManager.default.fileExists(atPath: $0 + "/oldapp-backup.sqlite") } == true,
                   "Set SEQDECK_WAL_FIXTURE to a directory holding oldapp-backup.sqlite from the real pre-v3 build"))
    func realPreV3BuildBackupVerifiesRestoresAndRecovers() async throws {
        let source = try #require(Self.realPreV3Fixture)
        let expected = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: source + "/expected.json"))) as! [String: [[String: String]]]
        let backup = directory.appendingPathComponent("picked/oldapp-backup.sqlite")
        try FileManager.default.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: source + "/oldapp-backup.sqlite", toPath: backup.path)
        let checksum = try RepositorySnapshots.fileSHA256(backup)
        let records = expected["records"]!
        // Verify Backup (plan §8 step 3): counts match, older schema upgrades privately.
        let verification = try BackupVerifier.verify(backup, activeDatabase: directory.appendingPathComponent("none.sqlite"))
        #expect(verification.isValid, "\(verification.problems)")
        #expect(verification.schemaVersion == 2 && verification.records == records.count && verification.imports == expected["imports"]!.count
                && verification.folders == expected["folders"]!.count && verification.trashed == records.filter { $0["deleted_at"] != "null" }.count)
        // Full restore over a v4 library: every v2 row arrives unchanged; the safety copy holds the replaced state.
        let live = try Repository(url: directory.appendingPathComponent("live/repository.sqlite"))
        let keep = try await live.importFASTA(urls: [file(">replaced\nACGT\n")], folderID: nil)
        let safety = try await live.restore(from: backup)
        let restored = try SQLite(path: live.databaseURL.path, mode: .readOnly)
        for (table, order) in contentTables(2) {
            #expect(try textRows(restored, "SELECT * FROM \(table) ORDER BY \(order)") == expected[table], "restored \(table)")
        }
        #expect(try SQLite(path: safety.path, mode: .readOnly).query("SELECT id FROM records")[0].string("id") == keep[0])
        // Selective restore: new identities, same DNA and original bytes, live in the chosen folder.
        let other = try Repository(url: directory.appendingPathComponent("other/repository.sqlite"))
        let destination = try await other.createFolder(name: "Restored", parentID: nil)
        let preview = try await other.previewBackup(at: backup)
        #expect(preview.schema == 2 && preview.records.count == records.count && preview.sourceLibraryID == nil)
        let chosen = Array(preview.records.map(\.id).prefix(3)) + preview.records.filter(\.inTrash).map(\.id).prefix(1)
        let copies = try await other.restoreRecords(from: preview, recordIDs: chosen, folderID: destination)
        #expect(Set(copies).isDisjoint(with: Set(chosen)))
        for (old, new) in zip(chosen, copies) {
            let row = try #require(records.first { $0["id"] == "text:" + old })
            let copy = try await other.record(id: new)
            #expect("text:" + copy.bases == row["bases"] && copy.summary.folderID == destination && copy.summary.deletedAt == nil)
            let original = try await other.originalSource(recordID: new)
            let importRow = try #require(expected["imports"]!.first { $0["id"] == row["import_id"] })
            #expect("blob:" + original.bytes.base64EncodedString() == importRow["original_bytes"])
        }
        // Recovery Mode over a damaged library.
        let damaged = directory.appendingPathComponent("damaged/repository.sqlite")
        try FileManager.default.createDirectory(at: damaged.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("damaged".utf8).write(to: damaged)
        let (recovered, evidence) = try Repository.recoverUnopened(at: damaged, from: backup)
        #expect(evidence != nil)
        #expect(try await recovered.records(trash: false).count + recovered.records(trash: true).count == records.count)
        // The picked backup was never written, and nothing appeared beside it.
        #expect(try RepositorySnapshots.fileSHA256(backup) == checksum)
        #expect(try FileManager.default.contentsOfDirectory(atPath: backup.deletingLastPathComponent().path) == ["oldapp-backup.sqlite"])
    }
}
