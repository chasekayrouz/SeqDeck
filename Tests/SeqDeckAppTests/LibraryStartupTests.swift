import AppKit
import CSQLite
import Foundation
import Testing
import SeqDeckCore
@testable import SeqDeckApp

@MainActor @Suite(.timeLimit(.minutes(1))) struct LibraryStartupTests {
    @Test func simultaneousWindowsWaitForOneMigrationAndReplayFinderOpensInOrder() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("repository.sqlite")
        try installReleasedV3(at: url)
        let gate = OpenGate()
        defer { gate.release() }
        let library = LibrarySession(databaseURL: url) { try await gate.open($0) }
        let recordID = "22222222-2222-4222-8222-222222222222"
        let folderID = "44444444-4444-4444-8444-444444444444"
        let saved = WorkspaceList(windows: [
            WorkspaceState(location: folderID, tabIDs: [recordID], activeID: recordID, inspectorVisible: false),
            WorkspaceState(location: "all", tabIDs: [recordID], activeID: recordID)
        ])
        try saved.save(to: library.workspaceURL)
        let windows = RepositoryWindows(library: library)
        let primary = windows.primary
        var restored: [UUID] = []
        windows.restoreRemaining { restored.append($0) }
        let secondID = try #require(restored.first)
        let second = try #require(windows.model(for: secondID))

        let app = NSApplication.shared
        let delegate = AppDelegate()
        let firstFile = try fasta("First", bases: "ACGTAC", in: directory)
        let secondFile = try fasta("Second", bases: "AACCGG", in: directory)
        delegate.application(app, open: [firstFile])
        delegate.windows = windows
        let window = NSWindow() // Bind an unordered window without running the application event loop.
        windows.bind(window, id: RepositoryWindows.primaryID)
        let firstStart = Task { await primary.start() }
        await gate.waitForEntry()
        let secondStarted = AsyncStream<Void>.makeStream()
        let secondStart = Task {
            secondStarted.continuation.finish()
            await second.start()
        }
        for await _ in secondStarted.stream {}
        // Even canceling the initial scene's waiter must leave the shared open in flight.
        firstStart.cancel()
        delegate.application(app, open: [secondFile])
        #expect(library.repository == nil && library.recoveryError == nil)
        #expect(!primary.initialWorkspaceLoaded && !second.initialWorkspaceLoaded)
        #expect(!primary.canMutate && !second.canMutate)
        #expect(primary.pendingImports.isEmpty && primary.importReviewPending == nil)
        #expect(WorkspaceList.load(from: library.workspaceURL) == saved)
        #expect(try pragma("user_version", at: url) == 3)
        #expect(!FileManager.default.fileExists(atPath: library.markerURL.path))

        // An unrelated sheet can continue holding imports after startup. This also lets
        // the test inspect the queued batches without running a native sheet or a timer.
        primary.quickOpenVisible = true
        gate.release()
        await firstStart.value
        await secondStart.value
        await primary.start()
        let repository = try #require(library.repository)
        #expect(primary.repository === repository && second.repository === repository)
        #expect(await gate.attempts.count == 1)
        #expect(library.openTask == nil && primary.initialWorkspaceLoaded && second.initialWorkspaceLoaded)
        #expect(primary.workspaceState == saved.windows[0] && second.workspaceState == saved.windows[1])
        #expect(primary.active?.bases == "ACGTN" && second.active?.versionID == primary.active?.versionID)
        #expect(primary.pendingImports.map(\.urls) == [[firstFile], [secondFile]])
        #expect(primary.pendingImports.map(\.destination) == [folderID, folderID])
        #expect(try pragma("user_version", at: url) == 4)
        let backups = try FileManager.default.contentsOfDirectory(at: library.backupDirectory, includingPropertiesForKeys: nil)
        let gateBackup = try #require(backups.first { $0.lastPathComponent.hasPrefix("SeqDeck-pre-migration-v3-") })
        #expect(backups.count == 1)
        #expect(try pragma("user_version", at: gateBackup) == 3)
        #expect(FileManager.default.fileExists(atPath: library.markerURL.path))

        primary.quickOpenVisible = false
        primary.flushPendingOpens()
        while let task = primary.importReviewPending?.task { await task.value }
        #expect(primary.pendingImports.isEmpty)
        let imported = try await repository.records().filter { ["First", "Second"].contains($0.name) }
        #expect(imported.count == 2 && imported.allSatisfy { $0.folderID == folderID })
    }

    @Test func damagedOpenKeepsFinderIntentThroughExplicitRecovery() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("repository.sqlite")
        let damaged = Data("isolated damaged repository".utf8)
        try damaged.write(to: url)
        let seed = try Repository(url: directory.appendingPathComponent("seed/repository.sqlite"))
        let input = try fasta("Seed", bases: "AACCGG", in: directory)
        let folderID = try await seed.createFolder(name: "Saved folder", parentID: nil)
        let ids = try await seed.importFASTA(urls: [input], folderID: folderID)
        let backup = try await seed.backup()
        let gate = OpenGate()
        defer { gate.release() }
        let library = LibrarySession(databaseURL: url) { try await gate.open($0) }
        let state = WorkspaceState(location: folderID, tabIDs: ids, activeID: ids.first)
        try WorkspaceList(windows: [state]).save(to: library.workspaceURL)
        let windows = RepositoryWindows(library: library)
        let model = windows.primary
        _ = NSApplication.shared
        let window = NSWindow()
        windows.bind(window, id: RepositoryWindows.primaryID)
        let start = Task { await model.start() }
        await gate.waitForEntry()
        let opened = try fasta("Finder", bases: "TGCACT", in: directory)
        windows.openFiles([opened])
        await model.recoverFromBackup(backup) // Recovery cannot race the original open.
        #expect(try Data(contentsOf: url) == damaged)
        gate.release()
        await start.value
        await model.start()
        #expect(library.recoveryError != nil && library.repository == nil)
        #expect(await gate.attempts.count == 1)
        #expect(!model.initialWorkspaceLoaded && !model.canMutate)
        #expect(model.pendingImports.isEmpty && model.importReviewPending == nil)
        #expect(try Data(contentsOf: url) == damaged)
        #expect(WorkspaceList.load(from: library.workspaceURL).windows == [state])

        await model.recoverFromBackup(backup)
        while let task = model.importReviewPending?.task { await task.value }
        let repository = try #require(library.repository)
        #expect(library.recoveryError == nil && model.initialWorkspaceLoaded)
        #expect(model.location == folderID)
        #expect(try await repository.records().contains { $0.name == "Finder" && $0.folderID == folderID })
        let backups = try FileManager.default.contentsOfDirectory(at: library.backupDirectory, includingPropertiesForKeys: nil)
        let evidence = try #require(backups.first { $0.lastPathComponent.hasPrefix("SeqDeck-damaged-") })
        #expect(try Data(contentsOf: evidence.appendingPathComponent(url.lastPathComponent)) == damaged)
    }

    @Test(arguments: [true, false])
    func quitWaitsForOpenAndHonorsBackupPreference(backupEnabled: Bool) async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("repository.sqlite")
        try installReleasedV3(at: url)
        do {
            let gate = OpenGate()
            defer { gate.release() }
            let library = LibrarySession(databaseURL: url) { try await gate.open($0) }
            let windows = RepositoryWindows(library: library)
            windows.primary.backUpOnQuit = backupEnabled
            let start = Task { await windows.primary.start() }
            await gate.waitForEntry()
            windows.openFiles([try fasta("Queued", bases: "AACCGG", in: directory)])
            let replies = AsyncStream<Void>.makeStream()
            var replyCount = 0
            let quit = windows.terminationReply { willQuit in
                #expect(willQuit)
                replyCount += 1
                replies.continuation.finish()
            }
            try #require(quit == .terminateLater)
            #expect(library.terminating && replyCount == 0)
            #expect(windows.terminationReply() == .terminateCancel)
            gate.release()
            for await _ in replies.stream {}
            await start.value
            #expect(replyCount == 1 && library.repository != nil)
            let repository = try #require(library.repository)
            let latest = try repository.latestBackup()
            if backupEnabled {
                let backup = try #require(latest)
                #expect(try await repository.verifyBackup(at: backup.url).isValid)
            } else {
                #expect(latest == nil)
            }
            #expect(!windows.primary.initialWorkspaceLoaded && !windows.primary.canMutate)
            #expect(windows.primary.pendingImports.isEmpty && windows.primary.importReviewPending == nil)
            #expect(!FileManager.default.fileExists(atPath: library.workspaceURL.path))
        }
        let reopened = AppModel(databaseURL: url)
        await reopened.start()
        #expect(reopened.recoveryError == nil && reopened.initialWorkspaceLoaded)
        #expect(reopened.records.count == 2)
    }

    /// Quit waiting for the open stops every window's start, so the open itself saves the close.
    @Test func windowClosedWhileQuitWaitsForOpenStaysClosed() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("repository.sqlite")
        try installReleasedV3(at: url)
        let gate = OpenGate()
        defer { gate.release() }
        let library = LibrarySession(databaseURL: url) { try await gate.open($0) }
        let recordID = "22222222-2222-4222-8222-222222222222"
        let folderID = "44444444-4444-4444-8444-444444444444"
        let saved = WorkspaceList(windows: [
            WorkspaceState(location: folderID, tabIDs: [recordID], activeID: recordID, inspectorVisible: false),
            WorkspaceState(location: "all", tabIDs: [recordID], activeID: recordID)
        ])
        try saved.save(to: library.workspaceURL)
        let bytes = try Data(contentsOf: library.workspaceURL)
        let windows = RepositoryWindows(library: library)
        windows.primary.backUpOnQuit = false
        var restored: [UUID] = []
        windows.restoreRemaining { restored.append($0) }
        let secondID = try #require(restored.first)
        let second = try #require(windows.model(for: secondID))
        let start = Task { await second.start() }
        await gate.waitForEntry()

        #expect(windows.shouldClose(RepositoryWindows.primaryID))
        windows.didClose(RepositoryWindows.primaryID)
        #expect(windows.model(for: RepositoryWindows.primaryID) == nil)
        #expect(try Data(contentsOf: library.workspaceURL) == bytes) // Still evidence of an unopened library.
        let replies = AsyncStream<Void>.makeStream()
        var atReply: WorkspaceList?
        let quit = windows.terminationReply { willQuit in
            #expect(willQuit)
            atReply = WorkspaceList.load(from: library.workspaceURL)
            replies.continuation.finish()
        }
        try #require(quit == .terminateLater)
        gate.release()
        for await _ in replies.stream {}
        await start.value
        #expect(library.repository != nil && !second.initialWorkspaceLoaded)
        #expect(atReply?.windows == [saved.windows[1]])
        #expect(WorkspaceList.load(from: library.workspaceURL).windows == [saved.windows[1]])
    }

    /// Recovery Mode writes nothing for a close; a successful restore saves it before any start.
    @Test func windowClosedInRecoveryModeStaysClosedAfterRestore() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("repository.sqlite")
        try Data("isolated damaged repository".utf8).write(to: url)
        let seed = try Repository(url: directory.appendingPathComponent("seed/repository.sqlite"))
        let folderID = try await seed.createFolder(name: "Saved folder", parentID: nil)
        let ids = try await seed.importFASTA(urls: [fasta("Seed", bases: "AACCGG", in: directory)], folderID: folderID)
        let backup = try await seed.backup()
        let library = LibrarySession(databaseURL: url)
        let first = WorkspaceState(location: folderID, tabIDs: ids, activeID: ids.first, inspectorVisible: false)
        let second = WorkspaceState(location: "all", tabIDs: ids, activeID: ids.first)
        try WorkspaceList(windows: [first, second]).save(to: library.workspaceURL)
        let bytes = try Data(contentsOf: library.workspaceURL)
        let windows = RepositoryWindows(library: library)
        var restored: [UUID] = []
        windows.restoreRemaining { restored.append($0) }
        let secondID = try #require(restored.first)
        await windows.primary.start()
        #expect(library.recoveryError != nil && library.repository == nil)

        #expect(windows.shouldClose(secondID))
        windows.didClose(secondID)
        #expect(try Data(contentsOf: library.workspaceURL) == bytes)
        #expect(try await library.recoverUnopened(from: backup) != nil)
        #expect(library.repository != nil && !windows.primary.initialWorkspaceLoaded)
        #expect(WorkspaceList.load(from: library.workspaceURL).windows == [first])
    }

    @Test func missingAndFutureLibrariesEnterRecoveryWithoutCreatingOrChangingTheDatabase() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("repository.sqlite")
        let missing = LibrarySession(databaseURL: url)
        try Data().write(to: missing.markerURL)
        await RepositoryWindows(library: missing).primary.start()
        #expect(missing.recoveryError?.contains("missing") == true)
        #expect(!FileManager.default.fileExists(atPath: url.path))

        try executeSQL("PRAGMA application_id = 0x53444B52; PRAGMA user_version = 5;", at: url)
        let original = try Data(contentsOf: url)
        let future = AppModel(databaseURL: url)
        await future.start()
        #expect(future.recoveryError?.contains("newer SeqDeck") == true)
        #expect(future.repository == nil && !future.initialWorkspaceLoaded)
        #expect(try Data(contentsOf: url) == original)
    }

    /// A library copied as its main file alone, and one Recovery Mode just installed, open
    /// as libraries instead of entering Recovery Mode, whose restore would replace them.
    @Test func librariesWithoutWALSidecarsOpenWithoutRecoveryMode() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let seedURL = directory.appendingPathComponent("seed/repository.sqlite")
        let seed = try Repository(url: seedURL)
        let ids = try await seed.importFASTA(urls: [fasta("Kept", bases: "ACGTAC", in: directory)], folderID: nil)
        let backup = try await seed.backup()
        try executeSQL("PRAGMA wal_checkpoint(TRUNCATE)", at: seedURL)
        let url = directory.appendingPathComponent("copied/repository.sqlite")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: seedURL, to: url)
        let copied = LibrarySession(databaseURL: url)
        await copied.open()
        #expect(copied.recoveryError == nil)
        #expect(try await copied.repository?.records().map(\.id) == ids)

        let recoveredURL = directory.appendingPathComponent("damaged/repository.sqlite")
        try FileManager.default.createDirectory(at: recoveredURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("damaged".utf8).write(to: recoveredURL)
        let damaged = LibrarySession(databaseURL: recoveredURL)
        await damaged.open()
        #expect(damaged.recoveryError != nil)
        #expect(try await damaged.recoverUnopened(from: backup) != nil)
        #expect(damaged.repository != nil)
        // A relaunch finds the files as they are now, even if the process ends here.
        let relaunched = LibrarySession(databaseURL: recoveredURL)
        await relaunched.open()
        #expect(relaunched.recoveryError == nil)
        #expect(try await relaunched.repository?.records().map(\.id) == ids)
    }

    /// A WAL or SHM sidecar left without its database identifies an existing library. Startup
    /// enters Recovery Mode instead of creating a library, which would make SQLite delete the
    /// WAL, and a restore keeps the sidecar as evidence.
    @Test(arguments: ["-wal", "-shm"])
    func sidecarWithoutItsDatabaseEntersRecoveryWithoutCreatingALibrary(suffix: String) async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let seed = try Repository(url: directory.appendingPathComponent("seed/repository.sqlite"))
        _ = try await seed.importFASTA(urls: [fasta("Seed", bases: "AACCGG", in: directory)], folderID: nil)
        let backup = try await seed.backup()
        let library = directory.appendingPathComponent("library", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let url = library.appendingPathComponent("repository.sqlite")
        let sidecar = URL(fileURLWithPath: url.path + suffix)
        let bytes = Data("changes not yet checkpointed".utf8)
        try bytes.write(to: sidecar)
        let session = LibrarySession(databaseURL: url) { _ in
            Issue.record("The repository was opened")
            throw SeqDeckError.message("unexpected open")
        }
        await session.open()
        #expect(session.recoveryError?.contains("repository file is missing") == true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: library.path) == [sidecar.lastPathComponent])
        #expect(try Data(contentsOf: sidecar) == bytes)

        let evidence = try #require(try await session.recoverUnopened(from: backup))
        #expect(session.repository != nil)
        #expect(try Data(contentsOf: evidence.appendingPathComponent(sidecar.lastPathComponent)) == bytes)
    }

    @Test func migrationBackupFailureDoesNotExposeALibrary() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("repository.sqlite")
        try installReleasedV3(at: url)
        let model = AppModel(databaseURL: url)
        try Data("blocks the backup directory".utf8).write(to: model.backupDirectory)
        await model.start()
        #expect(model.recoveryError?.localizedCaseInsensitiveContains("backup") == true)
        #expect(model.repository == nil && !model.initialWorkspaceLoaded)
        #expect(try pragma("user_version", at: url) == 3)
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func fasta(_ name: String, bases: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name + ".fasta")
        try Data(">\(name)\n\(bases)\n".utf8).write(to: url)
        return url
    }

    private func installReleasedV3(at url: URL) throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/released-v3.sql")
        try executeSQL(String(contentsOf: fixture, encoding: .utf8), at: url)
    }

    private func executeSQL(_ sql: String, at url: URL) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        try #require(sqlite3_open(url.path, &db) == SQLITE_OK)
        let result = sqlite3_exec(db, sql, nil, nil, nil)
        try #require(result == SQLITE_OK, "\(String(cString: sqlite3_errmsg(db)))")
    }

    private func pragma(_ key: String, at url: URL) throws -> Int {
        var db: OpaquePointer?, statement: OpaquePointer?
        defer { sqlite3_finalize(statement); sqlite3_close(db) }
        try #require(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        try #require(sqlite3_prepare_v2(db, "PRAGMA \(key)", -1, &statement, nil) == SQLITE_OK)
        try #require(sqlite3_step(statement) == SQLITE_ROW)
        return Int(sqlite3_column_int(statement, 0))
    }
}

private final class OpenGate: Sendable {
    actor Attempts {
        private(set) var count = 0
        func record() { count += 1 }
    }

    let attempts = Attempts()
    private let entered = AsyncStream<Void>.makeStream()
    private let unblocked = AsyncStream<Void>.makeStream()

    func open(_ url: URL) async throws -> Repository {
        await attempts.record()
        entered.continuation.finish()
        for await _ in unblocked.stream {}
        return try openOffMain(url)
    }

    func waitForEntry() async { for await _ in entered.stream {} }
    func release() { unblocked.continuation.finish() }

    private func openOffMain(_ url: URL) throws -> Repository {
        #expect(!Thread.isMainThread)
        return try Repository(url: url)
    }
}
