import Foundation
import Testing
@testable import SeqDeckCore

extension RepositoryTests {
    /// The real pre-v3 WAL-only library (main, `-wal` and `-shm` all present) is read by the
    /// read-only probe without its read-write fallback, and its main file and WAL are still
    /// byte-identical when the first migration step starts, by which time the pre-migration
    /// backup is published.
    @Test(.enabled(if: realPreV3Fixture != nil, "Set SEQDECK_WAL_FIXTURE to a library written by the real pre-v3 build"))
    func realPreV3BuildWALOnlyLibraryIsUnchangedUntilItsBackupExists() throws {
        let source = try #require(Self.realPreV3Fixture)
        let library = directory.appendingPathComponent("daily-shape", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        for name in ["repository.sqlite", "repository.sqlite-wal", "repository.sqlite-shm"] {
            try FileManager.default.copyItem(atPath: source + "/" + name, toPath: library.path + "/" + name)
        }
        let url = library.appendingPathComponent("repository.sqlite")
        func checksum(_ suffix: String) throws -> String { try RepositorySnapshots.fileSHA256(URL(fileURLWithPath: url.path + suffix)) }
        let original = (try checksum(""), try checksum("-wal"))
        do {
            let probe = try SQLite.probe(path: url.path)
            #expect(try pragma(probe, "user_version") == 2)
            #expect(try pragma(probe, "query_only") == 0, "the read-only connection, not the read-write fallback")
        }
        #expect(try (checksum(""), checksum("-wal")) == original, "the probe changed nothing")
        // Repository.init's own sequence, with the first step observing the files.
        let connection = try SQLite(path: url.path, mode: .snapshot)
        let backups = library.appendingPathComponent("Backups", isDirectory: true)
        var observed: (main: String, wal: String, backups: [String])?
        var steps = RepositorySchema.migrations
        let first = try #require(steps[3])
        steps[3] = { db in
            observed = (try checksum(""), try checksum("-wal"), try FileManager.default.contentsOfDirectory(atPath: backups.path))
            try first(db)
        }
        try Migrations.apply(connection, current: pragma(connection, "user_version"), target: Repository.schemaVersion,
                             backupDirectory: backups, steps: steps)
        let seen = try #require(observed)
        #expect(seen.main == original.0 && seen.wal == original.1, "no write before the first migration step")
        #expect(seen.backups.count == 1 && seen.backups[0].contains("pre-migration-v2"))
        #expect(try pragma(connection, "user_version") == Repository.schemaVersion)
    }
}
