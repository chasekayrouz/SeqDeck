import CSQLite
import Foundation
import Testing
@testable import SeqDeckCore

extension RepositoryTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SEQDECK_MEASURE_V3_MIGRATION"] == "1"))
    func measureV3ToV4MigrationAtScale() async throws {
        let staging = try RepositorySnapshots.privateStaging("SeqDeckV3Scale")
        let files = FileManager.default
        defer { try? files.removeItem(at: staging) }
        let liveURL = staging.appendingPathComponent("repository.sqlite")
        let baselineURL = staging.appendingPathComponent("baseline.sqlite")
        let backups = staging.appendingPathComponent("Backups")
        try releasedV3(at: liveURL)
        try extendV3ScaleFixture(at: liveURL, baselineURL: baselineURL)
        let v3Bytes = try #require(liveURL.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        try #require(!files.fileExists(atPath: backups.path))

        let clock = ContinuousClock()
        let start = clock.now
        let repo = try Repository(url: liveURL, upgrade: .approved(from: 3))
        let migration = start.duration(to: clock.now)

        let backupStart = clock.now
        let backupURL = try await repo.backup()
        let backup = backupStart.duration(to: clock.now)

        let verifyStart = clock.now
        let report = try await repo.verifyBackup(at: backupURL)
        let verification = verifyStart.duration(to: clock.now)

        try #require(report.isValid, "\(report.problems)")
        try #require(report.schemaVersion == 4)
        try #require(report.records == 25_000 && report.versions == 27_506)
        try #require(report.folders == 2 && report.imports == 3 && report.trashed == 1)
        let snapshots = try Repository.backups(in: backups)
        let preMigration = try #require(snapshots.first { $0.reason == "pre-migration-v3" })
        let deliberateBackup = try #require(snapshots.first { $0.reason == "backup" })
        try #require(snapshots.count == 2 && deliberateBackup.url.lastPathComponent == backupURL.lastPathComponent)
        for url in [preMigration.url, backupURL] {
            try #require(!files.fileExists(atPath: url.path + "-wal"))
            try #require(!files.fileExists(atPath: url.path + "-journal"))
        }

        let savedV3 = try SQLite(path: preMigration.url.path, mode: .readOnly)
        try assertV3RowsPreserved(in: savedV3, baselineURL: baselineURL, schema: 3)
        try RepositorySnapshots.validate(savedV3)
        let live = try SQLite(path: liveURL.path, mode: .readOnly)
        let savedV4 = try SQLite(path: backupURL.path, mode: .readOnly)
        for db in [live, savedV4] {
            try assertV3RowsPreserved(in: db, baselineURL: baselineURL, schema: 4)
            try #require(db.query("SELECT id FROM record_versions WHERE notes IS NOT NULL LIMIT 1").isEmpty)
            for table in ["version_operations", "record_notes", "record_links", "scratch_records"] {
                try #require(db.query("SELECT 1 FROM \(table) LIMIT 1").isEmpty, "unexpected backfill in \(table)")
            }
        }
        let identity = try textRows(live, "SELECT * FROM library_identity")
        let savedIdentity = try textRows(savedV4, "SELECT * FROM library_identity")
        try #require(identity.count == 1 && identity == savedIdentity)
        let preMigrationBytes = try #require(preMigration.url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        print("25,000 records / 27,506 versions, linked SQLite \(String(cString: sqlite3_libversion()))")
        print("File sizes in bytes: v3 input \(v3Bytes), v3 gate backup \(preMigrationBytes), v4 backup \(report.bytes)")
        print("Migration/open \(migration), backup \(backup), Verify Backup \(verification)")
    }

    /// Add genuine v3 rows under the released DDL and retain a pre-open reference snapshot.
    private func extendV3ScaleFixture(at url: URL, baselineURL: URL) throws {
        let db = try SQLite(path: url.path, mode: .snapshot)
        try #require(pragma(db, "user_version") == 3)
        let indices = 0..<24_997
        let date = "2026-01-01T00:00:00Z"
        let folderID = "44444444-4444-4444-8444-444444444444"
        let importID = "00000000-0000-4000-8000-000000000001"
        let bases = String(repeating: "ACGT", count: 256)
        let checksum = Repository.digest(Data(bases.utf8))
        let location = try LocationParser.parse("17..32", length: bases.utf8.count)
        var source = Data()
        for index in indices { source.append(contentsOf: ">Synthetic scale \(index)\r\n\(bases)\r\n".utf8) }
        try db.transaction {
            try db.execute("INSERT INTO imports VALUES (?, ?, ?, ?, ?)",
                           [.text(importID), .text("synthetic-scale.fasta"), .blob(source), .text(Repository.digest(source)), .text(date)])
            for index in indices {
                let id = UUID().uuidString
                let name = "Synthetic scale \(index)"
                try db.execute("""
                    INSERT INTO records (id, folder_id, import_id, name, original_header, bases, length, sha256, topology, created_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'unknown', ?)
                    """, [.text(id), .text(folderID), .text(importID), .text(name), .text(name), .text(bases),
                          .integer(bases.utf8.count), .text(checksum), .text(date)])
                let content = RecordVersionContent(name: name, originalHeader: name, bases: bases, topology: .unknown,
                                                   metadata: nil, features: [], notes: nil)
                var head = try VersionStorage.insert(db, recordID: id, number: 1, predecessorID: nil, originVersionID: nil,
                                                     kind: .imported, createdAt: date, content: content)
                if index.isMultiple(of: 10) {
                    let feature = SequenceFeature(id: UUID().uuidString, ordinal: 0, type: "misc_feature", label: "misc_feature",
                                                  rawLocation: "17..32", location: location, qualifiers: [], provenance: "Synthetic fixture")
                    let json = try AnnotationCoding.encode(feature)
                    try db.execute("INSERT INTO features VALUES (?, ?, ?, ?, ?, ?, ?)",
                                   [.text(feature.id), .text(id), .integer(feature.ordinal), .text(feature.label),
                                    .text(feature.searchNames), .text(json), .text(Repository.digest(Data(json.utf8)))])
                    head = try VersionStorage.insert(db, recordID: id, number: 2, predecessorID: head.id, originVersionID: nil,
                                                     kind: .annotation, createdAt: date, content: content.replacing(features: [feature]))
                }
                try db.execute("INSERT INTO record_heads VALUES (?, ?)", [.text(id), .text(head.id)])
            }
        }
        try db.copyContents(to: SQLite(path: baselineURL.path, mode: .snapshot))
    }

    private func assertV3RowsPreserved(in db: SQLite, baselineURL: URL, schema: Int) throws {
        try #require(pragma(db, "user_version") == schema)
        try #require(pragma(db, "application_id") == (schema == 3 ? 0 : RepositorySchema.applicationID))
        try db.execute("ATTACH DATABASE ? AS baseline", [.text(baselineURL.path)])
        for (table, columns) in contentTables(3).map({ ($0.0, "*") }) + [("record_versions", RepositorySchema.v3VersionColumns)] {
            let before = "SELECT \(columns) FROM baseline.\(table)"
            let after = "SELECT \(columns) FROM main.\(table)"
            try #require(db.query("\(before) EXCEPT \(after) LIMIT 1").isEmpty, "missing or changed v3 row in \(table), schema \(schema)")
            try #require(db.query("\(after) EXCEPT \(before) LIMIT 1").isEmpty, "extra or changed row in \(table), schema \(schema)")
        }
        try db.execute("DETACH DATABASE baseline")
    }
}
