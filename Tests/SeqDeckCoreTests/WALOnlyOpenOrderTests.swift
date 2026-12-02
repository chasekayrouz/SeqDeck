import Foundation
import Testing
@testable import SeqDeckCore

extension RepositoryTests {
    /// A WAL-only library is still byte-identical when the first migration step
    /// starts on the gate connection, with its pre-migration backup already published.
    @Test(.enabled(if: realPreV3Fixture != nil, "Set SEQDECK_WAL_FIXTURE to a library written by the real pre-v3 build"))
    func realPreV3BuildWALOnlyLibraryIsUnchangedUntilItsBackupExists() throws {
        let source = try #require(Self.realPreV3Fixture)
        let library = directory.appendingPathComponent("daily-shape", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        for name in ["repository.sqlite", "repository.sqlite-wal", "repository.sqlite-shm"] {
            try FileManager.default.copyItem(atPath: source + "/" + name, toPath: library.path + "/" + name)
        }
        let url = library.appendingPathComponent("repository.sqlite")
        // Read checksums in a separate process. Closing another descriptor on the
        // main database in this process would drop SQLite's POSIX locks.
        func checksum(_ suffix: String) throws -> String {
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
            process.arguments = ["-a", "256", url.path + suffix]
            process.standardOutput = output
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
            return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        let original = (try checksum(""), try checksum("-wal"))
        let connection = try SQLite.exclusiveGate(at: url)
        #expect(try pragma(connection, "user_version") == 2)
        let backups = library.appendingPathComponent("Backups", isDirectory: true)
        var observed: (main: String, wal: String, backups: [String])?
        var steps = RepositorySchema.migrations
        let first = try #require(steps[3])
        steps[3] = { db in
            observed = (try checksum(""), try checksum("-wal"), try FileManager.default.contentsOfDirectory(atPath: backups.path))
            try first(db)
        }
        try Migrations.apply(connection, current: pragma(connection, "user_version"), target: Repository.schemaVersion, upgrade: .approved(from: 2),
                             backupDirectory: backups, steps: steps)
        let seen = try #require(observed)
        #expect(seen.main == original.0 && seen.wal == original.1, "no write before the first migration step")
        #expect(seen.backups.count == 1 && seen.backups[0].contains("pre-migration-v2"))
        #expect(try pragma(connection, "user_version") == Repository.schemaVersion)
    }
}
