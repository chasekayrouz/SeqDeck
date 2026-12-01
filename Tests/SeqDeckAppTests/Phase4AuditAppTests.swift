import Foundation
import Testing
@testable import SeqDeckApp
@testable import SeqDeckCore

/// Checks the model’s backup status after restoring an isolated library.
@MainActor struct Phase4AuditAppTests {
    /// Restore resets exchange state, including the backup status; the library's Backups
    /// folder is unchanged, so the status must be read again rather than left at "Never".
    @Test func restoreRereadsTheBackupStatus() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SeqDeckAudit-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await Phase4IntegrationTests().populatedModel(in: dir)
        let snapshot = try #require(await model.backUp())
        try await Phase4IntegrationTests().eventually { model.lastBackup?.url.lastPathComponent == snapshot.lastPathComponent }
        await model.restoreBackup(from: snapshot)
        #expect(model.error == nil && !model.busy)
        try await Phase4IntegrationTests().eventually { model.lastBackup?.url.lastPathComponent == snapshot.lastPathComponent }
        #expect(model.backupStatusText != "Last backup: Never")
    }
}
