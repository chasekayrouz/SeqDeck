import AppKit
import CSQLite
import Foundation
import Testing
import SeqDeckCore
@testable import SeqDeckApp

@MainActor @Suite(.timeLimit(.minutes(1))) struct LibraryStartupTests {
    @Test func markerCollisionRefusesLaunchBeforeCreatingFiles() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("new")
        var names = ["library.initialized"]
        if pathconf(root.path, _PC_CASE_SENSITIVE) == 0 { names.append("library.INITIALIZED") }
        for name in names {
            let url = folder.appendingPathComponent(name)
            let result = LibraryLocation.resolve(bundleIdentifier: nil, environment: [:], arguments: [],
                                                 override: url, applicationSupport: root)
            guard case .failure(let refusal) = result else { Issue.record("Accepted marker as library"); continue }
            #expect(refusal.reason.contains("initialization marker"))
        }
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        let missing = root.appendingPathComponent("new.sqlite")
        try FileManager.default.createSymbolicLink(at: LibraryLocation.markerURL(for: missing), withDestinationURL: missing)
        let result = LibraryLocation.resolve(bundleIdentifier: nil, environment: [:], arguments: [],
                                             override: missing, applicationSupport: root)
        #expect(throws: LibraryRefusal.self) { try result.get() }
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }

    @Test func markerLinkedToLibraryBlocksOpenAndRecovery() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("db.sqlite"), marker = LibraryLocation.markerURL(for: url)
        let original = Data("damaged library".utf8)
        try original.write(to: url)
        let session = LibrarySession(databaseURL: url)
        await session.open()
        try #require(session.recoveryError != nil)
        try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: url)
        await #expect(throws: LibraryOpenError.libraryChanged) { try await session.recoverUnopened(from: root.appendingPathComponent("missing")) }
        guard case .libraryChanged = session.openState else { Issue.record("Expected changed-library screen"); return }
        try FileManager.default.removeItem(at: marker)
        try FileManager.default.linkItem(at: url, to: marker)
        await session.continueOpening(.refuse)
        guard case .libraryChanged = session.openState else { Issue.record("Expected changed-library screen"); return }
        #expect(try Data(contentsOf: url) == original)
        #expect(try Data(contentsOf: marker) == original)
    }

    @Test func simultaneousWindowsWaitForOneMigrationAndReplayFinderOpensInOrder() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("repository.sqlite")
        try installReleasedV3(at: url)
        let gate = OpenGate(on: .approved(from: 3))
        defer { gate.release() }
        let library = LibrarySession(databaseURL: url) { url, approval in try await gate.open(url, approval) }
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
        await library.open()
        let firstStart = Task { await library.continueOpening(.approved(from: 3)) }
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
        let library = LibrarySession(databaseURL: url) { url, approval in try await gate.open(url, approval) }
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
            let gate = OpenGate(on: .approved(from: 3))
            defer { gate.release() }
            let library = LibrarySession(databaseURL: url) { url, approval in try await gate.open(url, approval) }
            let windows = RepositoryWindows(library: library)
            windows.primary.backUpOnQuit = backupEnabled
            await library.open()
            let start = Task { await library.continueOpening(.approved(from: 3)) }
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
        let gate = OpenGate(on: .approved(from: 3))
        defer { gate.release() }
        let library = LibrarySession(databaseURL: url) { url, approval in try await gate.open(url, approval) }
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
        await library.open()
        let start = Task { await library.continueOpening(.approved(from: 3)) }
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
        do {
            let damaged = LibrarySession(databaseURL: recoveredURL)
            await damaged.open()
            #expect(damaged.recoveryError != nil)
            #expect(try await damaged.recoverUnopened(from: backup) != nil)
            #expect(damaged.repository != nil)
        }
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
        let session = LibrarySession(databaseURL: url) { _, _ in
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
        await model.library.continueOpening(.approved(from: 3))
        #expect(model.recoveryError?.localizedCaseInsensitiveContains("backup") == true)
        #expect(model.repository == nil && !model.initialWorkspaceLoaded)
        #expect(try pragma("user_version", at: url) == 3)
    }

    @Test func secondLaunchRefusesInAChildBeforePresentation() async throws {
        let temp = try temporaryDirectory()
        let canonical = try #require(realpath(temp.path, nil))
        defer { free(canonical) }
        let directory = URL(fileURLWithPath: String(cString: canonical))
        defer { try? FileManager.default.removeItem(at: directory) }
        // The alias lock sorts first and does not exist yet. The destination lock
        // already belongs to this process, exercising partial acquisition cleanup.
        let real = directory.appendingPathComponent("z.sqlite"), alias = directory.appendingPathComponent("a.sqlite")
        try installReleasedV3(at: real)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
        let workspace = real.deletingPathExtension().appendingPathExtension("workspace.json")
        try Data("existing workspace".utf8).write(to: workspace)
        _ = try SeqDeckLauncher.prepareLibrary(.success(.explicit(real)), version: "1.2.3").get()
        func snapshot() throws -> [String: Data] {
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            return try Dictionary(uniqueKeysWithValues: names.map { ($0, try Data(contentsOf: directory.appendingPathComponent($0))) })
        }
        var expected = try snapshot()
        expected["a.lock"] = Data()
        let result = try await #require(processExitsWith: .exitCode(EX_CONFIG), observing: [\.standardOutputContent]) { [alias = alias as URL, directory = directory as URL] in
            let location = LibraryLocation.resolve(bundleIdentifier: nil, environment: ["SEQDECK_DATABASE_PATH": alias.path],
                                                   arguments: [], override: nil, applicationSupport: directory.appendingPathComponent("test-support"))
            guard case .failure(let refusal) = SeqDeckLauncher.prepareLibrary(location, version: "2.0.0") else { exit(EXIT_FAILURE) }
            FileHandle.standardOutput.write(Data((refusal.title + "\n" + refusal.reason).utf8))
            exit(EX_CONFIG)
        }
        let message = String(decoding: result.standardOutputContent, as: UTF8.self)
        #expect(message.contains("This library is already open.\nSeqDeck 1.2.3 (process ID \(getpid())) has this library open. This launch didn’t change the library itself."))
        let after = try snapshot()
        #expect(after.keys.sorted() == expected.keys.sorted())
        for (name, bytes) in expected { #expect(after[name] == bytes, "File changed: \(name)") }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: alias.path) == real.path)
    }

    @Test func quitAtUpgradePromptLeavesOriginalLibraryAndWorkspaceIntact() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("repository.sqlite")
        try installReleasedV3(at: url)
        let library = LibrarySession(databaseURL: url)
        let saved = WorkspaceList(windows: [WorkspaceState(), WorkspaceState()])
        try saved.save(to: library.workspaceURL)
        let database = try Data(contentsOf: url), workspace = try Data(contentsOf: library.workspaceURL)
        let windows = RepositoryWindows(library: library)
        await windows.primary.start()
        guard case .awaitingUpgrade(3, 4) = library.openState else { Issue.record("Expected upgrade confirmation"); return }
        #expect(library.openTask == nil && library.recoveryError == nil && !windows.primary.canMutate)
        #expect(windows.shouldClose(RepositoryWindows.primaryID))
        windows.didClose(RepositoryWindows.primaryID)
        windows.primary.backUpOnQuit = true
        #expect(windows.primary.beginQuitBackup { _ in Issue.record("Quit unexpectedly started a backup") } == .terminateNow)
        #expect(!library.quitBackupRunning)
        #expect(windows.terminationReply() == .terminateNow)
        #expect(try Data(contentsOf: url) == database && Data(contentsOf: library.workspaceURL) == workspace)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: directory.path)) == ["repository.sqlite", "repository.workspace.json"])
    }

    @Test func quitWaitingForFormatCheckRunsBackupDecisionAtTheUpgradePrompt() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("repository.sqlite")
        try installReleasedV3(at: url)
        let bytes = try Data(contentsOf: url)
        let gate = OpenGate()
        defer { gate.release() }
        let library = LibrarySession(databaseURL: url) { try await gate.open($0, $1) }
        let windows = RepositoryWindows(library: library)
        windows.primary.backUpOnQuit = true
        let start = Task { await windows.primary.start() }
        await gate.waitForEntry()
        let reply = AsyncStream<Bool>.makeStream()
        let decision = windows.terminationReply {
            reply.continuation.yield($0)
            reply.continuation.finish()
        }
        try #require(decision == .terminateLater)
        gate.release()
        var replies: [Bool] = []
        for await value in reply.stream { replies.append(value) }
        await start.value
        guard case .awaitingUpgrade(3, 4) = library.openState else { Issue.record("Expected an unapproved upgrade"); return }
        #expect(replies == [true] && !library.quitBackupRunning)
        #expect(try Data(contentsOf: url) == bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["repository.sqlite"])
    }

    @Test func changedLibraryAtLaunchOffersQuitAndRelaunch() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("alias.sqlite"), target = directory.appendingPathComponent("first.sqlite")
        try Data().write(to: target)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        let location = LibraryLocation.resolve(bundleIdentifier: nil, environment: [:], arguments: [],
                                               override: url, applicationSupport: directory)
        _ = try location.get()
        try FileManager.default.removeItem(at: target)
        guard case .failure(let refusal) = SeqDeckLauncher.prepareLibrary(location, version: "1.2.3") else {
            Issue.record("Expected launch refusal"); return
        }
        #expect(refusal.title == "SeqDeck could not lock this library.")
        #expect(refusal.reason == "The library or its lock file changed during launch. Quit SeqDeck and open it again.")
    }

    @Test(arguments: ["upgrade", "in use", "recovery"], ["second.sqlite", "first.db"])
    func delayedOpenRefusesRetargetedDatabaseLink(screen: String, secondName: String) async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = directory.appendingPathComponent("first.sqlite"), second = directory.appendingPathComponent(secondName)
        let alias = directory.appendingPathComponent("alias.sqlite")
        if screen == "recovery" { try Data("damaged".utf8).write(to: first) }
        else { try installReleasedV3(at: first) }
        try installReleasedV3(at: second)
        let before = try Data(contentsOf: second)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: first)
        let lock = try SeqDeckLauncher.prepareLibrary(.success(.explicit(alias)), version: "1.2.3").get()
        let session = LibrarySession(location: .explicit(alias), lock: lock) { url, approval in
            if screen == "in use" { throw LibraryOpenError.inUse }
            return try Repository(url: url, upgrade: approval, lock: lock)
        }
        await session.open()
        switch (screen, session.openState) {
        case ("upgrade", .awaitingUpgrade(3, 4)), ("in use", .inUse), ("recovery", .failed): break
        default: Issue.record("Unexpected initial startup screen"); return
        }
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: second)
        if screen == "recovery" {
            await #expect(throws: LibraryOpenError.libraryChanged) { try await session.recoverUnopened(from: first) }
        } else {
            await session.continueOpening(screen == "upgrade" ? .approved(from: 3) : .refuse)
        }
        guard case .libraryChanged = session.openState else { Issue.record("Expected changed-library screen"); return }
        #expect(try Data(contentsOf: second) == before)
        #expect(FileManager.default.fileExists(atPath: LibraryLock.url(for: second).path) == (secondName == "first.db"))
        #expect(!FileManager.default.fileExists(atPath: session.backupDirectory.path))
    }

    @Test func approvalLoadsEveryWaitingWorkspace() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("repository.sqlite")
        try installReleasedV3(at: url)
        let library = LibrarySession(databaseURL: url)
        let windows = RepositoryWindows(library: library)
        let second = try #require(windows.model(for: windows.prepareWindow()))
        await windows.primary.start()
        await second.start()
        #expect(!second.workspaceReady && !windows.primary.workspaceReady)
        await library.continueOpening(.refuse)
        await library.continueOpening(.approved(from: 2))
        guard case .awaitingUpgrade(3, 4) = library.openState else { Issue.record("A stale press authorized an upgrade"); return }
        #expect(!FileManager.default.fileExists(atPath: library.backupDirectory.path))
        await library.continueOpening(.approved(from: 3))
        #expect(library.repository != nil && windows.primary.workspaceReady && second.workspaceReady)
        #expect(windows.primary.repository === second.repository)
        #expect(try FileManager.default.contentsOfDirectory(atPath: library.backupDirectory.path).count == 1)
    }

    @Test(arguments: [false, true])
    func recoveryRefusesAnotherProcessesSQLiteLocks(shm: Bool) async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let active = directory.appendingPathComponent("repository.sqlite")
        let damaged = Data("damaged repository".utf8)
        try damaged.write(to: active)
        let library = LibrarySession(databaseURL: active)
        await library.open()
        try #require(library.recoveryError != nil)
        let seed = try Repository(url: directory.appendingPathComponent("seed/repository.sqlite"))
        let backup = try await seed.backup()
        let entry = shm ? URL(fileURLWithPath: active.path + "-shm") : active
        if shm { try Data().write(to: entry) }
        let child = Process(), output = Pipe(), input = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-I", "-c", """
            import fcntl, sys
            file = open(sys.argv[1], "rb")
            fcntl.lockf(file, fcntl.LOCK_SH, 1, int(sys.argv[2]))
            print("R", end="", flush=True)
            sys.stdin.read()
            """, entry.path, shm ? "128" : "1073741826"]
        child.standardOutput = output
        child.standardInput = input
        try child.run()
        defer { try? input.fileHandleForWriting.close(); child.waitUntilExit() }
        try output.fileHandleForWriting.close()
        try #require(try output.fileHandleForReading.read(upToCount: 1) == Data("R".utf8))
        await #expect(throws: LibraryOpenError.inUse) { try await library.recoverUnopened(from: backup) }
        guard case .inUse = library.openState else { Issue.record("Expected in-use screen"); return }
        #expect(library.recoveryError == nil && library.openTask == nil)
        await library.continueOpening(.refuse)
        guard case .inUse = library.openState else { Issue.record("Retry offered recovery over a locked file"); return }
        #expect(try Data(contentsOf: active) == damaged)
        #expect(!FileManager.default.fileExists(atPath: library.backupDirectory.path))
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
    private let waitingFor: LibraryUpgrade
    init(on approval: LibraryUpgrade = .refuse) { waitingFor = approval }
    private let entered = AsyncStream<Void>.makeStream()
    private let unblocked = AsyncStream<Void>.makeStream()

    func open(_ url: URL, _ upgrade: LibraryUpgrade) async throws -> Repository {
        guard upgrade == waitingFor else { return try openOffMain(url, upgrade) }
        await attempts.record()
        entered.continuation.finish()
        for await _ in unblocked.stream {}
        return try openOffMain(url, upgrade)
    }

    func waitForEntry() async { for await _ in entered.stream {} }
    func release() { unblocked.continuation.finish() }

    private func openOffMain(_ url: URL, _ upgrade: LibraryUpgrade) throws -> Repository {
        #expect(!Thread.isMainThread)
        return try Repository(url: url, upgrade: upgrade)
    }
}
