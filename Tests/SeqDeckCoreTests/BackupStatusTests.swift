import Foundation
import Testing
@testable import SeqDeckCore

extension RepositoryTests {
    func fingerprint(_ url: URL) throws -> String { Repository.digest(try Data(contentsOf: url)) }

    @Test func quitBackupIncludesAScratchpadOnlyLibrary() async throws {
        let repo = try Repository(url: databaseURL)
        #expect(try await repo.backUpOnQuitIfNeeded() == nil)
        let ids = try await repo.createRecords(pastedText: ">scratch\nACGT", folderID: nil, scratch: true)
        #expect(try await repo.folderCounts().total == 0)
        let backup = try #require(try await repo.backUpOnQuitIfNeeded())
        let report = try await repo.verifyBackup(at: backup)
        #expect(report.isValid && report.records == 1)
        let copy = try SQLite(path: backup.path, mode: .readOnly)
        #expect(try copy.query("SELECT record_id FROM scratch_records").map { $0.string("record_id") } == ids)
        #expect(try await repo.backUpOnQuitIfNeeded() == nil)
    }

    @Test func backupStatusUsesNamedTimestampsNotModificationTimes() async throws {
        let repo = try Repository(url: databaseURL)
        #expect(try repo.latestBackup() == nil && repo.needsBackup())
        _ = try await repo.importFASTA(urls: [file(">a\nACGT\n")], folderID: nil)
        let first = try await repo.backup()
        let parsed = try #require(RepositorySnapshots.parse(first.lastPathComponent))
        #expect(parsed.reason == "backup" && abs(parsed.date.timeIntervalSinceNow) < 60)
        try await Task.sleep(nanoseconds: 5_000_000)
        let second = try await repo.backup()
        // A later modification time does not make the older backup the newest.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(3600)], ofItemAtPath: first.path)
        let safety = repo.backupDirectory.appendingPathComponent("SeqDeck-before-restore-2099-01-01_00-00-00-000Z-ABCDEF12.sqlite")
        let migration = repo.backupDirectory.appendingPathComponent("SeqDeck-pre-migration-v2-2098-01-01_00-00-00-000Z-ABCDEF12.sqlite")
        for url in [safety, migration] { try Data("snapshot".utf8).write(to: url) }
        for name in ["notes.txt", "SeqDeck-backup-garbage.sqlite", "SeqDeck-backup-2099-13-01_00-00-00-000Z-ABCDEF12.sqlite"] {
            try Data("x".utf8).write(to: repo.backupDirectory.appendingPathComponent(name))
        }
        try Data().write(to: repo.backupDirectory.appendingPathComponent("SeqDeck-backup-2099-01-01_00-00-00-000Z-00000000.sqlite"))
        let all = try Repository.backups(in: repo.backupDirectory)
        #expect(all.map(\.reason) == ["before-restore", "pre-migration-v2", "backup", "backup"])
        #expect(Array(all.map(\.url.lastPathComponent).suffix(2)) == [second.lastPathComponent, first.lastPathComponent])
        #expect(try repo.latestBackup()?.url.lastPathComponent == second.lastPathComponent)
        #expect(!repo.needsBackup())
        #expect(repo.needsBackup(olderThan: 3600, now: Date().addingTimeInterval(7200)))
        #expect(try Repository.backups(in: directory.appendingPathComponent("missing")).isEmpty)
    }

    @Test func verifyBackupReportsProblemsWithoutChangingFiles() async throws {
        let repo = try Repository(url: databaseURL)
        let folder = try await repo.createFolder(name: "Keep", parentID: nil)
        let marker = "ACGTTGCAACGTTGCAAAAACCCCGGGGTTTTACGT"
        let ids = try await repo.importFASTA(urls: [file(">keep\n\(marker)\n>gone\nGGCC\n")], folderID: folder)
        try await repo.setTrashed(ids: [ids[1]], trashed: true)
        try await repo.renameRecord(id: ids[0], name: "kept")
        let backup = try await repo.backup()
        let before = try fingerprint(backup)
        let siblings = try listing(repo.backupDirectory)
        let good = try await repo.verifyBackup(at: backup)
        #expect(good.isValid, "\(good.problems)")
        #expect(good.schemaVersion == Repository.schemaVersion && good.records == 2 && good.trashed == 1 && good.imports == 1 && good.folders == 1 && good.versions == 3)
        let size = try Data(contentsOf: backup).count
        #expect(good.sha256 == before && good.date != nil && good.bytes == size)
        #expect(try fingerprint(backup) == before)
        #expect(try listing(repo.backupDirectory) == siblings)

        let bytes = try Data(contentsOf: backup)
        func candidate(_ name: String, _ data: Data) throws -> URL {
            let url = directory.appendingPathComponent(name)
            try data.write(to: url)
            return url
        }
        // Change every stored copy of the DNA (live row, version and source) without breaking SQLite's structure.
        var damaged = bytes
        var searchStart = damaged.startIndex
        while let range = damaged.range(of: Data(marker.utf8), in: searchStart..<damaged.endIndex) {
            damaged[range.lowerBound] = UInt8(ascii: "T"); searchStart = range.upperBound
        }
        let unrelated = directory.appendingPathComponent("unrelated.sqlite")
        try SQLite(path: unrelated.path, mode: .snapshot).execute("CREATE TABLE notes (id TEXT)")
        let impostor = directory.appendingPathComponent("impostor.sqlite")
        let other = try SQLite(path: impostor.path, mode: .snapshot)
        try other.execute("CREATE TABLE notes (id TEXT)")
        try other.execute("PRAGMA user_version = 1")
        let newer = try candidate("newer.sqlite", bytes)
        try SQLite(path: newer.path, mode: .snapshot).execute("PRAGMA user_version = 99")
        let cases: [(URL, String)] = [
            (try candidate("truncated.sqlite", bytes.prefix(bytes.count / 2)), "malformed"),
            (try candidate("damaged.sqlite", damaged), "checksum"),
            (unrelated, "not a SeqDeck repository"),
            (impostor, "schema"),
            (newer, "newer SeqDeck"),
            (try candidate("text.sqlite", Data("not a database".utf8)), "not a SQLite database")
        ]
        for (url, expected) in cases {
            let fingerprintBefore = try fingerprint(url)
            let report = try await repo.verifyBackup(at: url)
            #expect(!report.isValid, "\(url.lastPathComponent)")
            #expect(report.problems.joined().contains(expected), "\(url.lastPathComponent): \(report.problems)")
            #expect(try fingerprint(url) == fingerprintBefore)
        }
        for suffix in ["-journal", "-wal", "-shm"] {
            #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("damaged.sqlite").path + suffix))
        }
        await #expect(throws: (any Error).self) { try await repo.verifyBackup(at: directory.appendingPathComponent("missing.sqlite")) }
        // A file with a hot journal beside it is not a closed backup.
        let journaled = try candidate("journaled.sqlite", bytes)
        try Data("journal".utf8).write(to: URL(fileURLWithPath: journaled.path + "-journal"))
        await #expect(throws: (any Error).self) { try await repo.verifyBackup(at: journaled) }
    }

    @Test func verifyBackupRejectsLiveSourcesAndAliasesBeforeCopying() async throws {
        let repo = try Repository(url: databaseURL)
        let ids = try await repo.importFASTA(urls: [file(">live\nACGTTGCA\n")], folderID: nil)
        let symbolic = directory.appendingPathComponent("symbolic.sqlite")
        let hard = directory.appendingPathComponent("hard.sqlite")
        try FileManager.default.createSymbolicLink(at: symbolic, withDestinationURL: databaseURL)
        for url in [databaseURL, symbolic] {
            do {
                _ = try await repo.verifyBackup(at: url)
                Issue.record("Accepted the active repository at \(url.lastPathComponent)")
            } catch {
                #expect(error.localizedDescription.contains("active repository"))
            }
        }
        try FileManager.default.removeItem(at: symbolic)
        // Even a missing active path must be rejected before any file read is attempted.
        let missing = directory.appendingPathComponent("missing-active.sqlite")
        do {
            _ = try BackupVerifier.verify(missing, activeDatabase: missing)
            Issue.record("Accepted the active path")
        } catch {
            #expect(error.localizedDescription.contains("active repository"))
        }
        let backup = try await repo.backup()
        // Exercise inode identity on a closed snapshot; creating a hard link to an
        // open SQLite file invalidates its file-identity checks on macOS.
        try FileManager.default.linkItem(at: backup, to: hard)
        do {
            _ = try BackupVerifier.verify(hard, activeDatabase: backup)
            Issue.record("Accepted a hard link to the active file")
        } catch {
            #expect(error.localizedDescription.contains("active repository"))
        }
        try FileManager.default.removeItem(at: hard)
        let alias = directory.appendingPathComponent("backup-alias.sqlite")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: backup)
        let before = try fingerprint(backup)
        for suffix in ["-wal", "-journal"] {
            let sidecar = URL(fileURLWithPath: backup.path + suffix)
            try Data("live sidecar".utf8).write(to: sidecar)
            for url in [backup, alias] {
                await #expect(throws: (any Error).self) { try await repo.verifyBackup(at: url) }
            }
            #expect(try fingerprint(backup) == before)
            #expect(try Data(contentsOf: sidecar) == Data("live sidecar".utf8))
            try FileManager.default.removeItem(at: sidecar)
        }
        #expect(try await repo.record(id: ids[0]).bases == "ACGTTGCA")
        #expect(try await repo.verifyBackup(at: backup).isValid)
    }

    @Test func verifyBackupUpgradesOlderSchemasPrivately() async throws {
        let url = directory.appendingPathComponent("v1.sqlite")
        let db = try SQLite(path: url.path, mode: .snapshot)
        try RepositorySchema.createV1(db)
        let source = Data(">old\nACGT\n".utf8), timestamp = Repository.now()
        try db.execute("INSERT INTO imports VALUES ('i', 'old.fasta', ?, ?, ?)", [.blob(source), .text(Repository.digest(source)), .text(timestamp)])
        try db.execute("""
            INSERT INTO records(id, folder_id, import_id, name, original_header, bases, length, sha256, created_at)
            VALUES (?, NULL, 'i', 'old', 'old', 'ACGT', 4, ?, ?)
            """, [.text(UUID().uuidString), .text(Repository.digest(Data("ACGT".utf8))), .text(timestamp)])
        try db.execute("PRAGMA user_version = 1")
        let before = try fingerprint(url)
        let repo = try Repository(url: databaseURL)
        let report = try await repo.verifyBackup(at: url)
        #expect(report.isValid, "\(report.problems)")
        #expect(report.schemaVersion == 1 && report.records == 1 && report.versions == nil && report.date == nil)
        #expect(try fingerprint(url) == before)
    }
}
