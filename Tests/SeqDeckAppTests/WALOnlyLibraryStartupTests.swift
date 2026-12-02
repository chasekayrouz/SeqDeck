import Foundation
import Testing
import SeqDeckCore
@testable import SeqDeckApp

/// The daily library's shape through the app's open path: a WAL-only pre-v3 library with its
/// `.initialized` marker and no Backups folder, from `SEQDECK_WAL_FIXTURE`.
@MainActor @Suite struct WALOnlyLibraryStartupTests {
    nonisolated static let fixture = ProcessInfo.processInfo.environment["SEQDECK_WAL_FIXTURE"].flatMap { $0.isEmpty ? nil : $0 }

    @Test(.enabled(if: fixture != nil, "Set SEQDECK_WAL_FIXTURE to a library written by the real pre-v3 build"))
    func sessionUpgradesTheDailyShapeWithItsBackup() async throws {
        let source = try #require(Self.fixture)
        let expected = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: source + "/expected.json"))) as! [String: [[String: String]]]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("WALOnlyStartup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        for name in ["repository.sqlite", "repository.sqlite-wal", "repository.sqlite-shm"] {
            try FileManager.default.copyItem(atPath: source + "/" + name, toPath: library.path + "/" + name)
        }
        try Data().write(to: library.appendingPathComponent("repository.initialized"))
        let session = LibrarySession(databaseURL: library.appendingPathComponent("repository.sqlite"))
        await session.open()
        await session.continueOpening(.approved(from: 2))
        #expect(session.recoveryError == nil, "\(session.recoveryError ?? "")")
        let repository = try #require(session.repository)
        let live = try await repository.records(trash: false), trash = try await repository.records(trash: true)
        #expect(Set((live + trash).map { "text:" + $0.id }) == Set(try #require(expected["records"]).compactMap { $0["id"] }))
        let backups = try FileManager.default.contentsOfDirectory(atPath: session.backupDirectory.path)
        #expect(backups.count == 1 && backups[0].contains("pre-migration-v2"), "\(backups)")
    }
}
