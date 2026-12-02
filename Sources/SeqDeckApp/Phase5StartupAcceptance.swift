#if DEBUG
import AppKit
import SeqDeckCore

/// The debug observer starts with AppKit, before the asynchronous library open completes.
@MainActor enum Phase5StartupAcceptance {
    static func runIfRequested(windows: RepositoryWindows, deliverAtBoundary: @MainActor ([URL]) -> Void) async {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--phase5-startup"), arguments.indices.contains(index + 2),
              let preferences = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"],
              let path = ProcessInfo.processInfo.environment["SEQDECK_DATABASE_PATH"],
              URL(fileURLWithPath: path).resolvingSymlinksInPath() == windows.library.databaseURL.resolvingSymlinksInPath(),
              windows.library.directory.deletingLastPathComponent().lastPathComponent.hasPrefix("SeqDeckStartup."),
              URL(fileURLWithPath: preferences).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
                == windows.library.directory.resolvingSymlinksInPath().deletingLastPathComponent() else { return }
        let mode = arguments[index + 1]
        let output = URL(fileURLWithPath: arguments[index + 2], isDirectory: true)
        let model = windows.primary
        let driver = Phase4Driver(output: output)
        do {
            try driver.require(!AppModel.isHarnessRun, "The executable uses the real application termination path")
            try await driver.until("Primary repository window mounted") { model.nativeWindow?.isVisible == true }
            guard let window = model.nativeWindow else { throw SeqDeckError.message("No primary window") }
            driver.window = window
            let accessibility = Process()
            accessibility.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            accessibility.arguments = ["-e", "tell application \"System Events\" to get entire contents of first window of (first application process whose unix id is \(ProcessInfo.processInfo.processIdentifier))"]
            accessibility.standardOutput = FileHandle.nullDevice
            accessibility.standardError = FileHandle.nullDevice
            try accessibility.run()
            await Task.detached { accessibility.waitUntilExit() }.value
            let expected = WorkspaceList.load(from: output.appendingPathComponent("Expected-Workspace.json"))
            if mode == "busy" {
                try await driver.until("In-use screen is resting with recovery unavailable") {
                    driver.hasText("Another program is using this library.", in: window) && model.recoveryError == nil && windows.library.openTask == nil
                }
                try driver.capture("00-Library-In-Use")
                try await driver.until("Second library window is visible") {
                    windows.library.workspaces.contains { $0 !== model && $0.nativeWindow?.isVisible == true }
                }
                windows.library.workspaces.first { $0 !== model }?.nativeWindow?.performClose(nil)
                try await driver.until("Primary window stays open") {
                    windows.library.workspaces.count == 1 && window.isVisible
                }
                try Data().write(to: output.appendingPathComponent("in-use-shown"))
                try await driver.until("External SQLite reader closed") {
                    FileManager.default.fileExists(atPath: output.appendingPathComponent("holder-closed").path)
                }
                try driver.press("Try Again", in: window)
                try await driver.until("Retry reaches the upgrade confirmation") {
                    driver.hasText("Upgrade Library", in: window) && windows.library.openTask == nil
                }
                try driver.finish("PASS: Closing the last window at the upgrade confirmation requests Quit")
                window.performClose(nil)
                return // The script verifies process exit and the library bytes.
            } else if ["quit", "opening", "decline"].contains(mode) {
                try await driver.until("Upgrade confirmation is resting with no open task") {
                    driver.hasText("Upgrade Library", in: window) && windows.library.openTask == nil
                }
                try requireUpdateMenu(enabled: false, driver: driver)
                try driver.capture("00-Upgrade-Confirmation")
                if mode == "decline" {
                    try await driver.focus(window)
                    try driver.finish("PASS: Command-Q at the upgrade confirmation")
                    driver.post(12, flags: .maskCommand)
                    return // The script checks the exit and the original bytes.
                }
                try driver.press("Upgrade Library", in: window)
                try await driver.until("Approved open starts") { windows.library.openTask != nil }

                try driver.require(windows.library.openTask != nil && model.repository == nil, "A real v3 open is in flight with no repository handle")
                try await driver.until("Opening view painted while v3 migration runs") {
                    driver.hasText("Opening SeqDeck Library", in: window) && windows.library.openTask != nil
                }
                try driver.capture("01-Opening-Library")
                if mode == "quit" {
                    try driver.require(model.backUpOnQuit, "Back up on quit is enabled in the private preferences")
                    // The driver normally pauses after key-up. Observe the deferred state immediately
                    // so AppKit can exit naturally as soon as the migration and backup finish.
                    try await driver.focus(window)
                    driver.post(12, flags: .maskCommand)
                    try await driver.until("Native Command-Q enters deferred termination during the open") {
                        windows.library.terminating && windows.library.openTask != nil
                    }
                    try await driver.until("Finishing Before Quit view rendered") {
                        driver.hasText("Finishing Before Quit", in: window)
                    }
                    try driver.capture("02-Finishing-Before-Quit")
                    try driver.finish("PASS: Native Cmd-Q deferred while migration was in flight")
                    return // The AppKit termination delegate owns exit. The script verifies both backups.
                }

                try await driver.key(44, flags: [.maskCommand, .maskAlternate], to: window)
                try await driver.until("Keyboard Shortcuts responds while migration runs") {
                    NSApp.keyWindow?.title == "Keyboard Shortcuts" && windows.library.openTask != nil
                }
                let help = NSApp.keyWindow
                driver.window = help
                try driver.capture("02-Responsive-Help-Window")
                help?.performClose(nil)
                window.makeKeyAndOrderFront(nil)
                driver.window = window
                try driver.require(windows.library.openTask != nil && !model.workspaceReady, "Finder event is sent before workspace restoration")
                try deliverFile(output.appendingPathComponent("Finder-Startup.fasta"), using: driver, deliverAtBoundary: deliverAtBoundary)
                try driver.require(windows.library.openTask != nil && !model.workspaceReady, "Delegate received the file while startup was in flight")
                try await requireWorkspace(windows, expected: expected, driver: driver, imported: true)
                try await requireImported("Finder Startup", filename: "Finder-Startup.fasta", in: windows, output: output, driver: driver)
            } else if mode == "reopen" {
                try await requireWorkspace(windows, expected: expected, driver: driver, imported: false)
                try driver.require(try await model.repository?.integrityCheck() == "ok", "Migrated library opens after deferred quit and passes SQLite integrity")
                try await driver.focus(window)
                try requireUpdateMenu(enabled: true, driver: driver)
                try driver.capture("01-Reopened-After-Deferred-Quit")
                let backups = try Repository.backups(in: model.backupDirectory)
                guard let quitBackup = backups.first(where: { $0.reason == "backup" }),
                      let repository = model.repository else { throw SeqDeckError.message("No deliberate quit backup to verify") }
                let verified = try await repository.verifyBackup(at: quitBackup.url)
                try driver.require(verified.isValid && verified.schemaVersion == 4, "SeqDeck Verify Backup accepts the native quit snapshot as schema 4")
            } else if mode == "recovery" {
                try await driver.until("Recovery Mode mounted after failed open") {
                    model.recoveryError != nil && driver.hasText("Repository Recovery", in: window)
                }
                try driver.capture("01-Recovery-Mode")
                try deliverFile(output.appendingPathComponent("Finder-Recovery.fasta"), using: driver, deliverAtBoundary: deliverAtBoundary)
                try driver.require(model.repository == nil && !model.workspaceReady, "Recovery delivery waits for a usable repository")
                await model.recoverFromBackup(output.appendingPathComponent("Candidate.sqlite"))
                try await requireImported("Finder Recovery", filename: "Finder-Recovery.fasta", in: windows, output: output, driver: driver)
                try driver.capture("02-Recovered-Queued-File")
            } else {
                throw SeqDeckError.message("Unknown startup case \(mode)")
            }
            try driver.finish("PASS: Native Phase 5 startup \(mode)")
            model.backUpOnQuit = false // The native backup requirement is isolated to the deferred-quit case.
            NSApp.terminate(nil)
        } catch {
            try? driver.capture("Failure")
            try? driver.finish("FAIL: \(error.localizedDescription)")
            exit(EXIT_FAILURE)
        }
    }

    private static func requireUpdateMenu(enabled: Bool, driver: Phase4Driver) throws {
        let menu = NSApp.mainMenu?.items.first?.submenu
        if let menu { menu.delegate?.menuNeedsUpdate?(menu); menu.update() }
        try driver.require(menu?.item(withTitle: "Check for Updates…")?.isEnabled == enabled,
                           "Check for Updates follows the active library workspace")
    }

    private static func deliverFile(_ url: URL, using driver: Phase4Driver,
                                    deliverAtBoundary: @MainActor ([URL]) -> Void) throws {
        try driver.require(FileManager.default.fileExists(atPath: url.path), "Synthetic Finder input exists")
        deliverAtBoundary([url])
        driver.evidence.append("Synthetic file URL delivered at the production AppDelegate open-documents callback. Finder and LaunchServices transport is outside this check.")
    }

    private static func requireWorkspace(_ windows: RepositoryWindows, expected: WorkspaceList,
                                         driver: Phase4Driver, imported: Bool) async throws {
        try driver.require(expected.windows.count == 2, "Fixture contains two persisted window states")
        func allMounted() -> Bool {
            windows.library.workspaces.count == 2 && windows.library.workspaces.allSatisfy { $0.nativeWindow?.isVisible == true && $0.workspaceReady }
        }
        for _ in 0..<2400 where !allMounted() { try await driver.pause(25) }
        try driver.require(allMounted(), "Both saved windows mount and load the shared repository")
        let actual = windows.library.workspaces.map(\.workspaceState)
        if imported {
            for (shown, saved) in zip(actual, expected.windows) {
                try driver.require(shown.location == saved.location && Array(shown.tabIDs.prefix(saved.tabIDs.count)) == saved.tabIDs,
                                   "The saved location and tab order survive startup file delivery")
            }
        } else {
            try driver.require(actual == expected.windows, "Both windows restore location, tab order, active record and inspector after deferred quit")
        }
    }

    private static func requireImported(_ name: String, filename: String, in windows: RepositoryWindows,
                                        output: URL, driver: Phase4Driver) async throws {
        try await driver.until("Queued file \(name) becomes a durable, opened record") {
            windows.library.workspaces.contains { workspace in
                workspace.tabs.contains { $0.summary.name == name } && workspace.nativeWindow?.attachedSheet == nil && !workspace.busy
            }
        }
        guard let repository = windows.library.repository else { throw SeqDeckError.message("No restored repository") }
        let matches = try await repository.records(search: name).filter { $0.name == name }
        try driver.require(matches.count == 1, "Finder input imports exactly once")
        let source = try await repository.originalSource(recordID: matches[0].id)
        try driver.require(try source.bytes == Data(contentsOf: output.appendingPathComponent(filename)), "Finder import retains the original synthetic bytes")
    }
}
#endif
