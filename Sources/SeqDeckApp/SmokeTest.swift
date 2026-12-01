#if DEBUG
import AppKit
import Foundation
import SeqDeckCore

/// App-model, mounted-renderer and native-menu acceptance checks using only a
/// fresh isolated repository. Does not replace OS-level mouse/keyboard testing.
extension AppModel {
    func runRecoverySmokeTestIfRequested() async {
        let missing = CommandLine.arguments.contains("--verify-missing")
        // Recovery replaces the open library from a backup, so only a resolved --smoke-test library may run it.
        guard Self.isHarnessRun, (CommandLine.arguments.contains("--verify-recovery") || missing), !recoverySmokeStarted else { return }
        recoverySmokeStarted = true
        let directory = databaseURL.deletingLastPathComponent()
        let result = directory.appendingPathComponent(missing ? "missing-result.txt" : "recovery-result.txt")
        do {
            guard repository == nil, recoveryError != nil else { throw SeqDeckError.message("Recovery Mode did not open") }
            if missing && !(recoveryError?.contains("missing") ?? false) { throw SeqDeckError.message("Missing library did not explain the error") }
            let backups = try FileManager.default.contentsOfDirectory(at: backupDirectory, includingPropertiesForKeys: nil)
            guard let backup = backups.first(where: { $0.lastPathComponent.hasPrefix("SeqDeck-backup-") }) else {
                throw SeqDeckError.message("No smoke backup")
            }
            await recoverFromBackup(backup)
            for _ in 0..<20 where records.count != 2 { try? await Task.sleep(for: .milliseconds(50)) }
            guard repository != nil, recoveryError == nil, records.count == 2 else {
                let direct = try await repository?.records().count ?? -1
                throw SeqDeckError.message("Recovery did not reopen the original records: repo=\(repository != nil), count=\(records.count), direct=\(direct), location=\(location), recovery=\(recoveryError ?? "nil"), error=\(error ?? "nil")")
            }
            if !missing {
                let evidenceDirectories = try FileManager.default.contentsOfDirectory(at: backupDirectory, includingPropertiesForKeys: nil)
                    .filter { $0.lastPathComponent.hasPrefix("SeqDeck-damaged-") }
                guard evidenceDirectories.count == 1,
                      try Data(contentsOf: evidenceDirectories[0].appendingPathComponent("repository.sqlite")) == Data("corrupt active repository for isolated recovery smoke test".utf8) else {
                    throw SeqDeckError.message("Damaged bytes were not preserved")
                }
            }
            try Data("PASS: \(missing ? "missing repository" : "corrupt repository") Recovery Mode entered, restored backup, reopened catalog\n".utf8).write(to: result)
        } catch { try? Data("FAIL: \(error.localizedDescription)\n".utf8).write(to: result) }
        NSApp.terminate(nil)
    }

    func runSmokeTestIfRequested() async {
        // These two need the real quit path, so they run on SEQDECK_DATABASE_PATH and check their own isolation.
        if CommandLine.arguments.contains("--phase5-acceptance") { await runPhase5Acceptance(); return }
        if CommandLine.arguments.contains("--phase4-quit-acceptance") { await runPhase4QuitAcceptance(); return }
        // Every other mode changes its library, so it needs the resolved --smoke-test library, not just its flag.
        guard Self.isHarnessRun else { return }
        if CommandLine.arguments.contains("--navigation-acceptance") { await runNavigationAcceptance(); return }
        if CommandLine.arguments.contains("--sidebar-acceptance") { await runSidebarAcceptance(); return }
        if CommandLine.arguments.contains("--annotation-acceptance") {await runAnnotationAcceptance();return}
        if CommandLine.arguments.contains("--comparison-acceptance") { await runComparisonAcceptance(); return }
        if CommandLine.arguments.contains("--phase4-acceptance") { await runPhase4Acceptance(); return }
        if CommandLine.arguments.contains("--phase3-acceptance") { await runPhase3Acceptance(); return }
        guard !CommandLine.arguments.contains("--verify-recovery"), !CommandLine.arguments.contains("--verify-missing"), let repository else { return }
        if CommandLine.arguments.contains("--visual-acceptance") {
            await runVisualAcceptance()
            return
        }
        if CommandLine.arguments.contains("--public-corpus") {
            await runPublicCorpusSmokeIfRequested(repository: repository)
            return
        }
        let directory = databaseURL.deletingLastPathComponent()
        let verifying = CommandLine.arguments.contains("--verify-workspace")
        let result = directory.appendingPathComponent(verifying ? "relaunch-result.txt" : "result.txt")
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw SeqDeckError.message(message) }
        }
        do {
            if verifying {
                let expected = WorkspaceState.load(from: directory.appendingPathComponent("expected-workspace.json"))
                try require(workspaceState == expected && tabs.count == 2, "Actual process relaunch restores IDs, order, active tab, location and inspector")
                try require(active?.summary.name == "pSeqDeck-renamed" && active?.features.count == 6 && active?.topology == .circular, "Relaunch loads fresh annotated snapshots")
                try require(error == nil, error ?? "Unexpected startup error")
                try Data("PASS: real process relaunch restored workspace and verified sequence snapshots\n".utf8).write(to: result)
                NSApp.terminate(nil)
                return
            }
            try require(try await repository.records().isEmpty, "Smoke test requires an empty isolated database")
            await createFolder("Plasmids")
            let parent = folderID!
            await createFolder("Freezer A")
            let folder = folderID!
            try require(folders.contains { $0.id == folder && $0.parentID == parent }, "Nested folder creation")
            let source = directory.appendingPathComponent("smoke.fasta")
            // Deterministic synthetic 74-bp block; see Fixtures/README.md.
            let repeatUnit = String(repeating: "ACGT", count: 8) + "GAATTC"
                + String(repeating: "TGCA", count: 6) + "GGATCC" + "ACGTAC"
            let bases = String(repeating: repeatUnit, count: 30)
            try Data(">Control\nACGTRYSWKMBDHVN\n".utf8).write(to: source)
            let annotatedSource = directory.appendingPathComponent("smoke.gb")
            let genbank = """
            LOCUS       pSeqDeck-test             \(bases.count) bp    DNA     circular SYN 01-JAN-2026
            DEFINITION  Synthetic app acceptance fixture.
            ACCESSION   SEQDECKSMOKE
            VERSION     SEQDECKSMOKE.1
            FEATURES             Location/Qualifiers
                 CDS             1..72
                                 /label="kanR synthetic CDS"
                                 /transl_table=11
                 gene            1..90
                                 /gene="kanR"
                 CDS             complement(100..180)
                                 /label="reverse coding region"
                 misc_feature    join(\(bases.count - 59)..\(bases.count),1..15)
                                 /label="origin-spanning"
                 misc_feature    240..420
                                 /label="overlapping region"
                 CDS             300..480
                                 /label="source disagreement"
                                 /translation="SOURCE"
            ORIGIN
                    1 \(bases.lowercased())
            //
            """
            try Data(genbank.utf8).write(to: annotatedSource)
            await importURLs([annotatedSource, source], destination: folder)
            let ids = records.map(\.id)
            try require(ids.count == 2, "Imported records appear")
            let plasmidID = records.first { $0.name == "pSeqDeck-test" }!.id
            let controlID = records.first { $0.name == "Control" }!.id
            await open(controlID)
            await open(plasmidID)
            try require(tabs.count == 2 && active?.bases == bases, "Open sequence tabs")
            try require(active?.features.count == 6 && active?.topology == .circular, "GenBank annotations and topology")
            globalSearch = true; search = "kanR"
            await refresh()
            try require(records.map(\.id) == [plasmidID], "Annotation-name global search")
            globalSearch = false; search = ""
            await refresh()
            await renameRecord(id: plasmidID, name: "pSeqDeck-renamed")
            await renameFolder(id: folder, name: "Freezer B")
            // Exercise the actual native rename dialog and its accepted result,
            // without relying on OS Accessibility permission or the user's data.
            let renameParent = NSApp.keyWindow
            let renameTimer = Timer(timeInterval: 0.2, repeats: false) { _ in
                MainActor.assumeIsolated {
                guard let sheet = renameParent?.attachedSheet, let view = sheet.contentView else { return }
                func editableField(in view: NSView) -> NSTextField? {
                    if let field = view as? NSTextField, field.isEditable { return field }
                    for child in view.subviews { if let field = editableField(in: child) { return field } }
                    return nil
                }
                guard let field = editableField(in: view) else { return }
                field.stringValue = "pSeqDeck-dialog-renamed"
                field.currentEditor()?.string = "pSeqDeck-dialog-renamed"
                try? self.capture(view: view, to: directory.appendingPathComponent("rename-dialog.png"))
                renameParent?.endSheet(sheet, returnCode: .alertFirstButtonReturn)
                }
            }
            RunLoop.main.add(renameTimer, forMode: .common)
            promptRenameRecord(plasmidID)
            for _ in 0..<100 where busy || active?.summary.name != "pSeqDeck-dialog-renamed" {
                try await Task.sleep(for: .milliseconds(50))
            }
            try require(!busy && active?.summary.name == "pSeqDeck-dialog-renamed", "Native rename dialog accepts edited label and finishes refreshing")
            await renameRecord(id: plasmidID, name: "pSeqDeck-renamed")
            try require(active?.summary.name == "pSeqDeck-renamed" && active?.bases == bases, "Rename updates tab metadata only")
            await moveRecords(ids: ids, folderID: nil)
            try require(tabs.count == 2 && active?.summary.folderID == nil && records.isEmpty, "Bulk move preserves open tab identity")
            await moveRecords(ids: ids, folderID: folder)
            await moveFolder(id: folder, parentID: nil)
            await deleteFolder(id: parent)
            try require(!folders.contains { $0.id == parent } && active?.summary.folderPath == "Freezer B", "Folder move/delete updates paths")
            focusSearch(global: true)
            search = "Freezer B"
            await refresh()
            try require(records.count == 2, "Global path search")
            search = "pSeqDeck-test"
            await refresh()
            try require(records.map(\.id) == [plasmidID], "Search original header after rename")
            search = ""
            globalSearch = false
            location = folder
            await refresh()
            await changeTrash(ids: ids, restore: false)
            try require(records.isEmpty && tabs.isEmpty, "Bulk Trash closes tabs")
            location = "trash"
            await refresh()
            try require(records.count == 2, "Trash catalog")
            await changeTrash(ids: ids, restore: true)
            try require(records.isEmpty, "Restore removes records from Trash")
            location = folder
            await refresh()
            await open(controlID)
            await open(plasmidID)
            guard let backup = await backUp() else { throw SeqDeckError.message(error ?? "Backup failed") }
            await renameRecord(id: plasmidID, name: "temporary mutation")
            await restoreBackup(from: backup)
            try require(active?.summary.name == "pSeqDeck-renamed" && active?.bases == bases && tabs.count == 2, "Repository restore reloads tabs")
            try require(error == nil, error ?? "Unexpected model error")
            inspectorVisible = false
            let anotherModel = AppModel(databaseURL: databaseURL)
            await anotherModel.start()
            try require(anotherModel.workspaceState == workspaceState && !anotherModel.inspectorVisible, "Inspector preference and workspace round trip")
            inspectorVisible = true
            try await Task.sleep(for: .milliseconds(600))
            // Exercise native menu dispatch and actual SwiftUI focus request.
            func findMenu(_ title: String, in menu: NSMenu?) -> NSMenuItem? {
                for item in menu?.items ?? [] {
                    if item.title == title { return item }
                    if let child = findMenu(title, in: item.submenu) { return child }
                }
                return nil
            }
            guard let commandWindow = nativeWindow else { throw SeqDeckError.message("No repository command window") }
            NSApp.activate(ignoringOtherApps: true)
            commandWindow.makeKeyAndOrderFront(nil)
            let driver = Phase4Driver(output: directory)
            try await driver.until("Repository command window is focused", quiet: true) {
                NSApp.keyWindow === commandWindow && self.library.windows?.focusedModel === self
            }
            try await driver.pause()
            try await driver.selectMenuItem("Search All Sequences", in: "Edit")
            try await driver.until("The native Edit menu selects global search", quiet: true) { globalSearch }
            search = "Freezer B"
            await refresh()
            try await Task.sleep(for: .milliseconds(300))
            try captureWindow(to: directory.appendingPathComponent("global-search.png"))
            // Realistic keystroke pacing through the mounted SwiftUI search field.
            for value in ["F", "Fr", "Fre", "Free", "Freez", "Freezer", "Freezer ", "Freezer B", "Freezer ", "Freezer", "Free", "F", ""] {
                search = value
                try await Task.sleep(for: .milliseconds(85))
            }
            try require(records.count == 2, "Incremental search settles after typing and deletion")
            globalSearch = false
            search = ""
            await refresh()
            moveRequest = MoveRequest(target: .records(ids), title: "Move 2 sequences")
            try await Task.sleep(for: .milliseconds(300))
            if let sheet = NSApp.windows.first(where: { $0.sheetParent != nil })?.contentView {
                try capture(view: sheet, to: directory.appendingPathComponent("move-sheet.png"))
            }
            moveRequest = nil
            try await Task.sleep(for: .milliseconds(300))
            func canvas(in view: NSView) -> NucleotideView? {
                if let match = view as? NucleotideView { return match }
                for child in view.subviews { if let match = canvas(in: child) { return match } }
                return nil
            }
            if let root = NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil })?.contentView,
               let sequenceView = canvas(in: root) {
                sequenceView.selectAll(nil)
                try require(selectedBases == 0..<bases.utf8.count, "Canvas selection coordinates")
                // Hit testing must work after a redraw of a different row.
                sequenceView.setNeedsDisplay(NSRect(x: 0, y: 150, width: 700, height: 5))
                sequenceView.displayIfNeeded()
                let click = sequenceView.convert(sequenceView.featurePoint(active!.features.first!.id)!, to: nil)
                if let event = NSEvent.mouseEvent(with: .leftMouseDown, location: click, modifierFlags: [], timestamp: 0,
                    windowNumber: sequenceView.window!.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                    sequenceView.mouseDown(with: event)
                }
                try require(selectedFeatureID == active?.features.first?.id, "Mounted annotation click after partial redraw")
                // Profile actual mounted AppKit redraws at plasmid scale, then
                // restore the ordinary acceptance record before screenshots.
                let stressDirectory = directory.appendingPathComponent("render-stress")
                let stressRepo = try Repository(url: stressDirectory.appendingPathComponent("repository.sqlite"))
                let stressBases = String(repeating: "ATG", count: 10000)
                var stressText = "LOCUS       render_stress 30000 bp DNA circular SYN 01-JAN-2026\nFEATURES             Location/Qualifiers\n"
                for i in 0..<200 {
                    stressText += "     CDS             \(i * 100 + 1)..\(i * 100 + 600)\n                     /label=\"CDS-\(i)\"\n"
                }
                stressText += "ORIGIN\n        1 \(stressBases)\n//\n"
                let stressURL = stressDirectory.appendingPathComponent("synthetic.gb")
                try Data(stressText.utf8).write(to: stressURL)
                let stressIDs = try await stressRepo.importSequences(urls: [stressURL], folderID: nil)
                let stressRecord = try await stressRepo.record(id: stressIDs[0])
                let layoutStart = Date()
                sequenceView.setRecord(stressRecord, onSelection: { _ in })
                let layoutMS = Date().timeIntervalSince(layoutStart) * 1000
                var redraws = [Double]()
                for i in 0..<30 {
                    let began = Date()
                    sequenceView.scroll(NSPoint(x: 0, y: Double(i * 400)))
                    sequenceView.setNeedsDisplay(sequenceView.visibleRect)
                    sequenceView.displayIfNeeded()
                    redraws.append(Date().timeIntervalSince(began) * 1000)
                }
                let metrics = "Mounted 30kb / 200 CDS: layout \(layoutMS) ms; 30 scroll/redraw steps median \(redraws.sorted()[15]) ms, max \(redraws.max()!) ms (not display FPS).\n"
                try Data(metrics.utf8).write(to: directory.appendingPathComponent("render-performance.txt"))
                sequenceView.setRecord(active!, onSelection: { self.selectedBases = $0 }, onFeatureSelection: { self.selectedFeatureID = $0 })
                selectedBases = nil
            } else { throw SeqDeckError.message("Sequence canvas did not mount") }
            // Capture both appearances directly from SeqDeck-owned views (no screen recording permission).
            for (appearance, filename) in [(NSAppearance.Name.aqua, "window-light.png"), (.darkAqua, "window-dark.png")] {
                NSApp.appearance = NSAppearance(named: appearance)
                try await Task.sleep(for: .milliseconds(250))
                try captureWindow(to: directory.appendingPathComponent(filename))
            }
            NSApp.appearance = NSAppearance(named: .aqua)
            for _ in 0..<40 where activeRestrictionResults.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
            try require(activeRestrictionResults["EcoRI"]?.count == 30, "Mounted restriction analysis on synthetic plasmid")
            let restrictionStart = Date()
            let allSites = RestrictionAnalysis.analyze(bases: bases, topology: .circular)
            let restrictionMS = Date().timeIntervalSince(restrictionStart) * 1000
            try require(allSites.count == RestrictionCatalog.enzymes.count, "Full offline enzyme catalog analysis")
            try Data("729-enzyme scan of 2,220 bp circular synthetic DNA: \(restrictionMS) ms.\n".utf8)
                .write(to: directory.appendingPathComponent("restriction-performance.txt"))
            selectedEnzymes = ["EcoRI", "BamHI"]
            digestsVisible = true
            try await Task.sleep(for: .milliseconds(220))
            try captureWindow(to: directory.appendingPathComponent("sequence-map-digests.png"))
            activeViewMode = .linear
            try await Task.sleep(for: .milliseconds(220))
            try captureWindow(to: directory.appendingPathComponent("linear-map.png"))
            activeViewMode = .plasmid
            try await Task.sleep(for: .milliseconds(220))
            try captureWindow(to: directory.appendingPathComponent("plasmid-map.png"))
            runDigest()
            try require(digestResult?.fragments.reduce(0, { $0 + $1.length }) == bases.count, "Mounted digest fragment sum")
            if let wrap = digestResult?.fragments.first(where: \.wrapsOrigin) {
                selectFragment(wrap)
                try require(selectedFragment?.id == wrap.id && !digestWorkspace, "Digest fragment selects origin-crossing source interval")
                try await Task.sleep(for: .milliseconds(120))
                try captureWindow(to: directory.appendingPathComponent("fragment-highlight.png"))
            } else { throw SeqDeckError.message("Circular digest lacks origin-crossing fragment") }
            runDigest()
            gelVisible = true
            try await Task.sleep(for: .milliseconds(220))
            try captureWindow(to: directory.appendingPathComponent("virtual-digest.png"))
            digestWorkspace = false; activeViewMode = .sequence; digestsVisible = false
            if let menu = findMenu("Back Up Repository…", in: NSApp.mainMenu)?.menu {
                menu.delegate?.menuNeedsUpdate?(menu)
                menu.update()
            }
            for title in ["Back Up Repository…", "Back Up to SeqDeck Backups", "Restore Repository from Backup…"] {
                try require(findMenu(title, in: NSApp.mainMenu)?.isEnabled == true, "Recovery command enabled: \(title)")
            }
            // Dispatch the registered close-tab action and verify it does not
            // delete the record. Reopen it before the process-relaunch check.
            if findMenu("Close Sequence Tab", in: NSApp.mainMenu) != nil,
               let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                            windowNumber: NSApp.keyWindow?.windowNumber ?? 0, context: nil, characters: "w", charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13) {
                if let menu = findMenu("Close Sequence Tab", in: NSApp.mainMenu)?.menu {
                    menu.delegate?.menuNeedsUpdate?(menu)
                    menu.update()
                }
                _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
                try await Task.sleep(for: .milliseconds(150))
                try require(tabs.count == 1, "Native Close Tab action")
                try require(try await repository.records().count == 2, "Closing tabs leaves records intact")
                await open(plasmidID)
            } else { throw SeqDeckError.message("Close Tab command missing") }
            saveWorkspace()
            try workspaceState.save(to: directory.appendingPathComponent("expected-workspace.json"))
            try require(error == nil, error ?? "Unexpected model error")
            try Data("PASS: folders, FASTA/GenBank import, annotation search/click/translation, rename, bulk moves, folder move/delete, tabs, Trash/restore, global search, backup/mutation/restore, workspace, native menu actions, canvas selection\n".utf8).write(to: result)
        } catch {
            try? Data("FAIL: \(error.localizedDescription)\n".utf8).write(to: result)
        }
        NSApp.terminate(nil)
    }

    private func captureWindow(to url: URL) throws {
        guard let view = NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil })?.contentView?.superview else {
            throw SeqDeckError.message("No visible application window")
        }
        try capture(view: view, to: url)
    }

    private func capture(view: NSView, to url: URL) throws {
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw SeqDeckError.message("No render buffer") }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw SeqDeckError.message("Could not encode render") }
        try png.write(to: url)
    }
}
#endif
