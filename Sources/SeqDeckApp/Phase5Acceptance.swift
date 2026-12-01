#if DEBUG
import AppKit
import SeqDeckCore

extension AppModel {
    func runPhase5Acceptance() async {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--phase5-acceptance"),
              arguments.indices.contains(index + 1),
              let preferences = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"],
              let path = ProcessInfo.processInfo.environment["SEQDECK_DATABASE_PATH"],
              URL(fileURLWithPath: path).resolvingSymlinksInPath() == databaseURL.resolvingSymlinksInPath(),
              URL(fileURLWithPath: preferences).resolvingSymlinksInPath().deletingLastPathComponent()
                == libraryDirectory.resolvingSymlinksInPath().deletingLastPathComponent(),
              libraryDirectory.deletingLastPathComponent().lastPathComponent.hasPrefix("SeqDeckPhase5."),
              let repository, let windows = library.windows else { return }

        let relaunch = arguments.contains("--verify-phase5-relaunch")
        let root = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
        let output = relaunch ? root.appendingPathComponent("Relaunch", isDirectory: true) : root
        let acceptance = Phase5Acceptance(model: self, repository: repository, windows: windows, output: output)
        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try await acceptance.run(relaunch: relaunch)
            try acceptance.driver.finish("PASS: Phase 5 \(relaunch ? "native relaunch" : "native acceptance")")
        } catch {
            try? acceptance.driver.capture("Failure")
            try? acceptance.driver.finish("FAIL: \(error.localizedDescription)")
            // End this isolated process even if the failing flow left a confirmation pending.
            exit(EXIT_FAILURE)
        }
        // Quit-backup has its own native test. Keep the ordinary harness's relaunch
        // independent of a deferred AppKit termination sent from a SwiftUI task.
        backUpOnQuit = false
        NSApp.terminate(nil)
    }
}

@MainActor final class Phase5Acceptance {
    let model: AppModel
    let repository: Repository
    let windows: RepositoryWindows
    let driver: Phase4Driver
    let command: CGEventFlags = .maskCommand
    let controlCommand: CGEventFlags = [.maskControl, .maskCommand]
    let shiftCommand: CGEventFlags = [.maskShift, .maskCommand]

    init(model: AppModel, repository: Repository, windows: RepositoryWindows, output: URL) {
        self.model = model
        self.repository = repository
        self.windows = windows
        driver = Phase4Driver(output: output)
    }

    func run(relaunch: Bool) async throws {
        try await wait("Primary repository window mounted") { self.model.nativeWindow?.isVisible == true }
        let window = try requireValue(model.nativeWindow, "Primary repository window")
        driver.window = window
        if relaunch { try await verifyRelaunch(); return }

        try driver.require(try await libraryRecords().isEmpty, "Fresh isolated library at \(model.libraryDirectory.path)")
        let clipboard = NSPasteboard.general
        let savedClipboard: [NSPasteboardItem] = (clipboard.pasteboardItems ?? []).map { item in
            let saved = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { saved.setData(data, forType: type) }
            }
            return saved
        }
        defer {
            clipboard.clearContents()
            if !savedClipboard.isEmpty { clipboard.writeObjects(savedClipboard) }
        }
        NSApp.activate(ignoringOtherApps: true)
        window.setContentSize(NSSize(width: 1340, height: 840))
        window.center()
        window.makeKeyAndOrderFront(nil)
        try await activateAccessibility()
        model.appearance = .light
        model.digestsVisible = false
        model.showCuts = false
        model.inspectorVisible = false

        let imported = try await repository.importSequences(urls: [
            try fixture("Reference.gb", Phase5Fixture.genBank("P5 Reference", bases: Phase5Fixture.reference, topology: "circular", feature: "30..66")),
            try fixture("Donor.gb", Phase5Fixture.genBank("P5 Donor", bases: Phase5Fixture.donor, topology: "linear", feature: "5..12"))
        ], folderID: nil)
        try driver.require(imported.count == 2, "Imported two synthetic GenBank fixtures (repository setup)")
        let reference = try await repository.record(id: imported[0])
        let donor = try await repository.record(id: imported[1])
        let source = try Data(contentsOf: driver.output.appendingPathComponent("Reference.gb"))
        let donorSource = try Data(contentsOf: driver.output.appendingPathComponent("Donor.gb"))
        await model.refresh()
        await model.open(reference.id)

        let arguments = CommandLine.arguments
        if arguments.contains("--phase5-bundles-only") {
            try await folderBundles(reference: reference, donor: donor, in: window)
        } else if arguments.contains("--phase5-windows-only") || arguments.contains("--phase5-delta-only") {
            _ = try await repository.setTopology(recordID: reference.id, to: .linear, expectedCurrentVersionID: reference.versionID)
            model.close(reference.id)
            await model.open(reference.id)
            if arguments.contains("--phase5-delta-only") {
                try await compareChanges(reference.id, in: window)
                try await scratchFile(in: window)
                try await selectionAndGestureDelta(reference: reference.id, secondRecord: donor.id, in: window)
            } else {
                try await multipleWindows(reference: reference.id, secondRecord: donor.id, in: window)
            }
        } else {
            try await editDNA(reference, in: window)
            try await wholeRecordEdits(reference.id, in: window)
            try await pasteFeatures(from: donor, into: reference.id, in: window)
            try await compareChanges(reference.id, in: window)
            try await editNotes(reference.id, in: window)
            let created = try await createAndDuplicate(reference.id, in: window)
            try await scratchTabs(in: window)
            try await scratchFile(in: window)
            try await exchange(reference: reference, source: source, in: window)
            try await multipleWindows(reference: reference.id, secondRecord: created, in: window)
        }

        try driver.require(try await repository.originalSource(recordID: reference.id).bytes == source
            && Data(contentsOf: driver.output.appendingPathComponent("Reference.gb")) == source,
            "Reference fixture and original import bytes preserved")
        let donorAfter = try await repository.record(id: donor.id)
        try driver.require(donorAfter.bases == donor.bases && donorAfter.features == donor.features, "Donor DNA and feature identities preserved")
        try driver.require(try await repository.originalSource(recordID: donor.id).bytes == donorSource
            && Data(contentsOf: driver.output.appendingPathComponent("Donor.gb")) == donorSource,
            "Donor fixture and original import bytes preserved")
        try driver.require(try await repository.integrityCheck() == "ok", "SQLite integrity check")
        driver.evidence.append("Coverage: PID-directed CGEvents for shortcuts, typing and context-menu selection. Mounted AppKit/SwiftUI controls and sheets, with menu actions or accessibility presses where indicated. Fixture setup, exact source range, stale writer and selected paths are in-process inputs. Window bitmaps composite sheets and exclude other apps and system menus.")
    }

    func editDNA(_ original: DNARecord, in window: NSWindow) async throws {
        let draft = try await beginDraft(in: window)
        try await key(119, in: window) // End
        try await key(0, in: window) // A
        let edited = original.bases + "A"
        try driver.require(String(decoding: draft.buffer.bases, as: UTF8.self) == edited, "Native End and A insert at the last bond")
        try await key(36, in: window)
        try await key(53, in: window)
        try driver.require(window.attachedSheet == nil && draft.hasChanges, "Return and Escape on the DNA canvas leave the edited draft open")
        try await unchanged(original)
        try await key(6, command, in: window)
        try driver.require(!draft.hasChanges, "Command-Z undoes typing only in the draft")
        try await unchanged(original)
        try await key(6, shiftCommand, in: window)
        try driver.require(draft.hasChanges, "Shift-Command-Z restores the edit in the draft")
        try await key(1, command, in: window)
        let review = try await sheet(window, "Edit DNA review")
        try await wait("Draft review is ready") { self.model.dnaReview?.canCommit == true }
        try driver.capture("01-Edit-DNA-Review")
        try await key(6, command, in: review)
        try driver.require(draft.hasChanges, "Command-Z in review does not undo draft typing")
        try await key(1, command, in: review)
        try await unchanged(original)
        try await key(53, in: review)
        try await closed(window)
        try driver.require(model.dnaDraft === draft && draft.hasChanges && !draft.isReviewing, "Escape dismisses review and preserves the draft")
        try await key(1, command, in: window)
        let second = try await sheet(window, "Reopened Edit DNA review")
        try await wait("Reopened review is ready") { self.model.dnaReview?.canCommit == true }
        try await key(36, in: second)
        try await closed(window)
        try await committed(original.id, after: original, kind: .dnaEdit, bases: edited)
        try driver.require(model.dnaDraft == nil, "Return commits review and exits Edit DNA")
    }

    func wholeRecordEdits(_ id: String, in window: NSWindow) async throws {
        var before = try await repository.record(id: id)
        model.selectedBases = 11..<12
        try await menu("Workspace", "Set Origin…", in: window)
        let origin = try await sheet(window, "Set Origin")
        try await wait("Origin preview ready") { self.model.dnaReview?.canCommit == true }
        try driver.capture("02-Set-Origin")
        try await key(36, in: origin)
        try await closed(window)
        let rotated = String(before.bases.dropFirst(11) + before.bases.prefix(11))
        try await committed(id, after: before, kind: .setOrigin, bases: rotated)
        before = try await repository.record(id: id)
        try await menu("Workspace", "Reverse Complement…", in: window)
        let reverse = try await sheet(window, "Reverse Complement")
        try await wait("Reverse Complement preview ready") { self.model.dnaReview?.canCommit == true }
        try driver.capture("03-Reverse-Complement")
        try await key(36, in: reverse)
        try await closed(window)
        let complemented = String(decoding: DNAAlphabet.reverseComplement(Array(rotated.utf8)), as: UTF8.self)
        try await committed(id, after: before, kind: .reverseComplement, bases: complemented)
        before = try await repository.record(id: id)
        try await menu("Workspace", "Set Topology…", in: window)
        let topology = try await sheet(window, "Set Topology")
        try await click("Linear", in: topology)
        try await wait("Linear topology preview ready") { self.model.topologyChange?.canCommit == true }
        try driver.capture("04-Set-Topology")
        try await key(36, in: topology)
        try await closed(window)
        try await committed(id, after: before, kind: .setTopology, bases: complemented)
        try driver.require(try await repository.record(id: id).topology == .linear, "Topology commits without changing DNA")
    }

    func pasteFeatures(from donor: DNARecord, into id: String, in window: NSWindow) async throws {
        await model.open(donor.id)
        model.selectedBases = 0..<16
        try await key(8, controlCommand, in: window)
        try driver.require(NSPasteboard.general.string(forType: .string) == String(donor.bases.prefix(16)), "Copy with Features shortcut copies the selected bases")
        let before = try await repository.record(id: id)
        await model.open(id)
        model.selectedBases = 0..<16
        try await key(9, controlCommand, in: window)
        let paste = try await sheet(window, "Paste with Features")
        try await wait("Feature paste preview ready") { self.model.featurePaste?.preview?.carried.count == 1 }
        try driver.capture("05-Paste-with-Features")
        try await key(36, in: paste)
        try await closed(window)
        try await committed(id, after: before, kind: .paste, bases: String(donor.bases.prefix(16) + before.bases.dropFirst(16)))
        let after = try await repository.record(id: id)
        let newFeatures = after.features.filter { feature in !before.features.contains { $0.id == feature.id } }
        try driver.require(newFeatures.count == 1 && newFeatures[0].id != donor.features[0].id
            && newFeatures[0].rawLocation == donor.features[0].rawLocation, "One carried feature lands at the expected location with a fresh ID")
    }

    func compareChanges(_ id: String, in window: NSWindow) async throws {
        let before = try await repository.record(id: id)
        let scopedChange = Phase5Fixture.mutate(before.bases, at: 125)
        let query = Phase5Fixture.mutate(scopedChange, at: 180)
        try await key(0, shiftCommand, in: window) // Shift-Command-A
        let session = try requireValue(model.comparisons[id], "Compare Sequences shortcut opened a session")
        model.browserVisible = false
        // File selection is supplied as fixture input. The comparison and Changes views are real.
        let read = try fixture("Comparison.fasta", ">P5 synthetic read\n\(query)\n")
        session.add(urls: [read])
        try await wait("Comparison finished") { !session.running && !session.results.isEmpty }
        try await click("Changes", in: window)
        try await wait("Changes ready") { session.showsChanges && session.changes.status == .ready }
        model.selectedBases = 120..<132
        let scope = try requireValue(ChangeScope(record: before, selection: model.sequenceSelection), "Scope from the selected reference bases")
        try await useScopedChangesMenu(in: window, scope: scope, session: session)
        try driver.require(session.changes.counts.accepted == 1 && session.changes.uncontestedPending == 1,
                           "Scope accepts one substitution and leaves the other uncontested proposal available")
        try await stageChanges(in: window)
        let review = try await sheet(window, "Accepted Changes")
        try driver.capture("06-Comparison-Review")

        // The second writer advances the head without notifying this window, to test the commit guard.
        _ = try await repository.setNotes(recordID: id, notes: "External comparison advance", expectedCurrentVersionID: before.versionID)
        let advanced = try await repository.record(id: id)
        try await key(36, in: review)
        try await closed(window)
        try await unchanged(advanced)
        try driver.require(session.changes.applyReview == nil && session.changes.notice != nil, "Return on an old comparison review cannot apply after a newer head")
        try driver.capture("07-Comparison-Stale-Review")

        try await stageChanges(in: window)
        try await key(36, in: try await sheet(window, "Current Accepted Changes"))
        try await closed(window)
        try await committed(id, after: advanced, kind: .acceptChanges, bases: scopedChange)
        try await press("Back to Sequence", in: window)
        model.browserVisible = true
    }

    func useScopedChangesMenu(in window: NSWindow, scope: ChangeScope, session: ComparisonSession) async throws {
        let title = "Accept Uncontested in Selection"
        let help = "Filter and bulk actions"
        try await driver.pause()
        let control = driver.nodes(window).first {
            driver.label($0) == help || driver.attribute($0, "accessibilityHelp") as? String == help
        }
        if let control, let frame = accessibilityFrame(of: control, in: window) {
            do {
                try trackMenuAction(title) {
                    try mouse(in: window, location: CGPoint(x: frame.midX, y: frame.midY), right: false)
                }
                try await driver.pause()
            } catch {
                driver.evidence.append("Bulk menu automation: \(error.localizedDescription)")
            }
        }
        if session.changes.counts.accepted == 0 {
            driver.evidence.append("Scoped Changes check uses the model action. Native activation of the bulk menu remains unverified.")
            session.changes.acceptAllUncontested(within: scope)
        }
    }

    func stageChanges(in window: NSWindow) async throws {
        if let id = model.activeID, model.comparisons[id]?.changes.canApply != true {
            try await press("Accept All Uncontested", in: window)
        }
        try await press("Apply Accepted Changes…", in: window)
    }

    func editNotes(_ id: String, in window: NSWindow) async throws {
        model.inspectorVisible = true
        let before = try await repository.record(id: id)
        let editor = try await notesEditor(in: window, containing: before.notes ?? "")
        try driver.require(window.makeFirstResponder(editor), "Mounted Notes editor took native text focus")
        try await key(0, command, in: window)
        try await text("Local note", in: window)
        try await key(36, in: window)
        try await text("Second line", in: window)
        try await key(53, in: window)
        try await key(1, command, in: window)
        try driver.require(editor.string.contains("\n") && editor.string.contains("Local note"), "Notes Return inserts a newline; Escape and Command-S preserve the typed draft")
        try await unchanged(before)
        try await key(6, command, in: window)
        try driver.require(editor.string != "Local note\nSecond line", "Notes Command-Z acts on the focused text editor")
        try await unchanged(before)
        try await key(6, shiftCommand, in: window)
        let submitted = editor.string
        try await press("Save", in: window)
        try await wait("Saved notes propagated") { self.model.active?.notes == submitted && !self.model.busy }
        try await committed(id, after: before, kind: .notes, bases: before.bases)
        try driver.capture("08-Notes-Saved")
        model.inspectorVisible = false
    }

    func createAndDuplicate(_ id: String, in window: NSWindow) async throws -> String {
        let paste = ">P5 New Record\r\nAACCGGTTacgt\r\n"
        let creation = try await startPaste(paste, scratch: false, in: window)
        try await click("Linear", in: creation)
        try driver.capture("09-Paste-New-Sequence")
        try await key(36, command, in: creation)
        try await closed(window)
        try await wait("New record opened") { self.model.active?.summary.name == "P5 New Record" }
        let created = try requireValue(model.active, "New record")
        let pastedSource = try await repository.originalSource(recordID: created.id).bytes
        try driver.require(created.bases == "AACCGGTTACGT" && created.topology == .linear
            && pastedSource == Data(paste.utf8), "Paste New Sequence stores declared topology and preserves exact pasted bytes")

        await model.open(id)
        model.selection = [id]
        let original = try await repository.record(id: id)
        try await key(2, command, in: window)
        let duplicate = try await sheet(window, "Duplicate")
        try driver.capture("10-Duplicate")
        try await key(36, in: duplicate)
        try await closed(window)
        let copy = try requireValue(model.active, "Opened duplicate")
        try await checkCopy(copy, of: original, kind: .duplicate, fullHistory: false)
        return created.id
    }

    func scratchTabs(in window: NSWindow) async throws {
        let texts = [">P5 Scratch One\nACTGGCATCG\n", ">P5 Scratch Two\nTACAACGCTA\n"]
        let before = try await libraryRecords()
        for (index, paste) in texts.enumerated() {
            try await key(36, command, in: try await startPaste(paste, scratch: true, in: window))
            try await closed(window)
            try await wait("Scratch tab \(index + 1) opened") { self.model.scratchTabs.count == index + 1 }
        }
        let ids = Set(model.scratchTabs.keys)
        let openTabs = model.tabs.map(\.id)
        try driver.require(try await libraryRecords() == before && ids.isDisjoint(with: model.workspaceState.tabIDs), "Scratch tabs leave neither repository rows nor saved workspace IDs")
        try driver.capture("11-Two-Scratch-Tabs")

        try await withAlert("Save the scratch tabs before closing?", choosing: "Cancel", capture: "12-Close-All-Cancel") {
            try self.contextAction("Close All Tabs", on: "P5 Scratch Two", in: window)
        }
        try driver.require(Set(model.scratchTabs.keys) == ids && model.tabs.map(\.id) == openTabs,
                           "Cancelling Close All keeps both unsaved tabs and every saved tab")
        try await withAlert("Save the scratch tabs before closing?", choosing: "Save to Scratchpad") {
            try self.contextAction("Close All Tabs", on: "P5 Scratch Two", in: window)
        }
        try await wait("Close All saved both scratch tabs and closed every tab") { self.model.tabs.isEmpty && self.model.scratchTabs.isEmpty && !self.model.busy }
        let scratch = try await repository.records(matching: .init(scratchpad: .only))
        let ordinary = try await repository.records()
        try driver.require(scratch.count == 2 && Set(ordinary.map(\.id)).isDisjoint(with: scratch.map(\.id)), "Both saved scratch records stay out of All Sequences")
        for (index, name) in ["P5 Scratch One", "P5 Scratch Two"].enumerated() {
            let row = try requireValue(scratch.first { $0.name == name }, name)
            try driver.require(try await repository.originalSource(recordID: row.id).bytes == Data(texts[index].utf8), "Saved \(name) preserves exact pasted bytes")
        }
        model.location = AppModel.scratchpadLocation
        await model.refresh()
        try await withAlert("Discard the Scratchpad?", choosing: "Move 2 to Trash", capture: "13-Discard-Scratchpad") {
            let button = try self.button("Discard Scratchpad…", in: window)
            try self.perform(button, action: "accessibilityPerformPress")
        }
        try await wait("Scratchpad discard finished") { !self.model.busy && self.model.folderCounts.scratch == 0 }
        let trashed = try await repository.records(matching: .init(trash: true, scratchpad: .only))
        try driver.require(Set(trashed.map(\.id)) == Set(scratch.map(\.id)), "Discard moves the same two scratch records to Trash")
        try await key(6, command, in: window)
        try await wait("Scratchpad Undo repopulates the location") { self.model.folderCounts.scratch == 2 && !self.model.busy }
        try driver.require(Set(try await repository.records(matching: .init(scratchpad: .only)).map(\.id)) == Set(scratch.map(\.id)), "Command-Z restores the original Scratchpad record IDs")
        model.location = "all"
        await model.refresh()
    }

    func scratchFile(in window: NSWindow) async throws {
        let input = Phase5Fixture.genBank("P5 File Scratch", bases: Phase5Fixture.donor, topology: "linear", feature: "5..12")
        let url = try fixture("Scratch-File.gb", input)
        let snapshot = try await libraryRecords()
        // Supply the already chosen path at the picker boundary. The app opens its normal scratch workspace.
        await model.openScratchFiles([url])
        let scratch = try requireValue(model.active, "Opened file scratch tab")
        try driver.require(model.isScratchTab(scratch.id) && scratch.features.count == 1 && scratch.bases == Phase5Fixture.donor,
                           "Open Without Importing path shows original file bases and annotation in a scratch tab")
        try driver.require(try await libraryRecords() == snapshot, "Opening a file scratch tab stores no repository rows")
        model.selectedFeatureID = scratch.features[0].id
        try await key(14, [.maskAlternate, .maskCommand], in: window)
        let editor = try await sheet(window, "Scratch file annotation editor")
        try await driver.type("Scratch marker renamed", in: editor)
        try driver.capture("24-Scratch-File-Annotation")
        try await key(36, in: editor)
        try await closed(window)
        try await wait("Scratch annotation is visible") { self.model.active?.features.first?.displayLabel == "Scratch marker renamed" }
        try driver.require(try await libraryRecords() == snapshot, "Native scratch annotation edit writes no durable record")
        try await key(6, command, in: window)
        try await wait("Scratch annotation Undo restores the source label") { self.model.active?.features == scratch.features }
        try await key(6, shiftCommand, in: window)
        try await wait("Scratch annotation Redo restores the edit") { self.model.active?.features.first?.displayLabel == "Scratch marker renamed" }

        try await press("Save to Library…", in: window)
        let promotion = try await sheet(window, "Scratch file promotion")
        try driver.capture("25-Scratch-File-Promotion")
        try await key(36, in: promotion)
        try await closed(window)
        let saved = try requireValue(model.active, "Promoted scratch file")
        try driver.require(saved.id != scratch.id && !model.isScratchTab(saved.id) && saved.bases == scratch.bases
            && saved.features.first?.displayLabel == "Scratch marker renamed", "Promotion creates a saved record with the edited annotation")
        try driver.require(try await repository.originalSource(recordID: saved.id).bytes == Data(input.utf8)
            && Data(contentsOf: url) == Data(input.utf8), "Promotion retains the exact original GenBank bytes")

        let dropped = try fixture("Option-Drop.fasta", ">P5 Drop First\r\nAACCTTGG\r\n>P5 Drop Second\r\nTCTGCAAA\r\n")
        let provider = try requireValue(NSItemProvider(contentsOf: dropped), "File drop item provider")
        let beforeDrop = try await libraryRecords()
        try driver.require(model.handleDrop([provider], on: .currentLocation, modifiers: .option), "Option-drop file provider accepted by the production drop handler")
        try await wait("Option-drop opens both source records") { self.model.scratchTabs.count == 2 && !self.model.busy }
        let unsaved = model.tabs.filter { model.isScratchTab($0.id) }
        try driver.require(unsaved.map(\.summary.name) == ["P5 Drop First", "P5 Drop Second"]
            && unsaved.map(\.bases) == ["AACCTTGG", "TCTGCAAA"], "Option-drop preserves record order and DNA")
        try driver.require(try await libraryRecords() == beforeDrop, "Option-drop creates only unsaved tabs")
        try driver.capture("26-Option-Drop-Scratch-Tabs")
        for tab in unsaved {
            model.activeID = tab.id
            try await driver.focus(window)
            try await withAlert("Save “\(tab.summary.name)” before closing it?", choosing: "Discard") {
                self.driver.post(13, flags: self.command)
            }
        }
        try await wait("Dropped scratch tabs discarded") { self.model.scratchTabs.isEmpty }
    }

    func exchange(reference: DNARecord, source: Data, in window: NSWindow) async throws {
        let original = try await repository.record(id: reference.id)
        await model.open(original.id)
        model.selection = [original.id]
        try await menu("Repository", "Export as SeqDeck Bundle…", in: window)
        let exportSheet = try await sheet(window, "Bundle export options")
        try await click("Full history", in: exportSheet)
        let session = try requireValue(model.bundleExport, "Bundle export session")
        try driver.require(session.recordIDs == [original.id] && session.history == .full, "Bundle export selected only the reference and full history")
        try driver.capture("14-Bundle-Export")
        // The production export entry point receives a scratch URL instead of automating the save panel.
        let bundle = driver.output.appendingPathComponent("P5 Exchange.seqdeck")
        await model.exportBundle(session, to: bundle)
        try await press("Done", in: exportSheet)
        try await closed(window)
        let bundleBytes = try Data(contentsOf: bundle)

        let existing = Set(try await libraryRecords().map(\.id))
        // Finder delivery uses the normal AppModel entry point. LaunchServices is outside this test.
        model.openExternal([bundle])
        let importSheet = try await sheet(window, "Bundle import review")
        try await wait("Bundle preview ready") { self.model.bundleImport?.preview != nil }
        try driver.require(Set(try await libraryRecords().map(\.id)) == existing, "Bundle preview stores nothing")
        try driver.capture("15-Bundle-Import")
        try await key(36, in: importSheet)
        try await closed(window)
        let imported = try requireValue(model.active, "Opened bundle import")
        try await checkCopy(imported, of: original, kind: .bundleImport, fullHistory: true)
        try driver.require(Set(try await libraryRecords().map(\.id)).subtracting(existing) == [imported.id]
            && Data(contentsOf: bundle) == bundleBytes, "Bundle import creates precisely one independent record and preserves bundle bytes")

        let backup = try await repository.backup()
        let backupBytes = try Data(contentsOf: backup)
        let beforeRestore = Set(try await libraryRecords().map(\.id))
        let libraryID = try await repository.libraryIdentity()
        model.previewBackupRecords(at: backup) // inject the file picked by the native Open panel
        let restore = try await sheet(window, "Selective backup restore")
        try await wait("Backup preview ready") { self.model.backupRecordRestore?.preview != nil }
        let selection = try requireValue(model.backupRecordRestore, "Backup record restore session")
        try driver.require(selection.included.isEmpty && selection.rows.count > 1, "Restore preview starts with multiple rows and none selected")
        // The two exchange records have the same name. Select the reference by its exact backup ID.
        selection.included = [original.id]
        try driver.capture("16-Selected-Backup-Restore")
        try await key(36, in: restore)
        try await closed(window)
        let restored = try requireValue(model.active, "Opened restored record")
        try await checkCopy(restored, of: original, kind: .backupRestore, fullHistory: true)
        let postRestore = Set(try await libraryRecords().map(\.id))
        let identity = try await repository.libraryIdentity()
        try driver.require(postRestore == beforeRestore.union([restored.id]) && identity == libraryID
            && Data(contentsOf: backup) == backupBytes, "Selected restore adds exactly one record, leaves every existing ID and library identity, and preserves backup bytes")
        for copy in [imported, restored] {
            try driver.require(try await repository.originalSource(recordID: copy.id).bytes == source, "Exchange copy \(copy.id) retains the reference's original import bytes")
        }
    }

    func openSecondWindow(recordID secondRecord: String, in first: NSWindow) async throws -> (AppModel, NSWindow, String) {
        model.browserVisible = false
        await model.open(secondRecord)
        let name = try requireValue(model.active?.summary.name, "Saved record tab")
        try await driver.focus(first)
        try await wait("Saved record tab is rendered") { self.tabFrame(name, in: first) != nil }
        try contextAction("Open in New Window", on: name, in: first, menuKey: 31) // O
        try await wait("Open in New Window opens a second workspace") {
            self.libraryWorkspaces.count == 2 && self.libraryWorkspaces.contains { $0 !== self.model && $0.workspaceReady && $0.activeID == secondRecord && $0.nativeWindow?.isVisible == true }
        }
        let secondModel = try requireValue(libraryWorkspaces.first { $0 !== model }, "Second workspace")
        let second = try requireValue(secondModel.nativeWindow, "Second repository window")
        try driver.require(secondModel.tabs.map(\.id) == [secondRecord], "Open in New Window opens only the requested saved record")
        return (secondModel, second, name)
    }

    func multipleWindows(reference id: String, secondRecord: String, in first: NSWindow) async throws {
        let (secondModel, second, name) = try await openSecondWindow(recordID: secondRecord, in: first)
        await model.open(id)
        try await driver.focus(second)
        try await driver.pause()
        try await key(3, command, in: second)
        try driver.require(secondModel.motifState.visible && !model.motifState.visible, "Command-F changes Find only in the front window")
        try await key(53, in: second)
        try driver.require(!secondModel.motifState.visible, "Escape dismisses front-window Find")

        // Copy Image uses the same mounted export target, without opening the
        // macOS Save panel service (which blocks during initialization on this host).
        let target = try secondModel.imageExportTarget()
        try driver.require(target.recordName == name, "Mounted image export target belongs to the front record")
        let otherMessage = model.message
        NSPasteboard.general.clearContents()
        try await menu("Edit", "Copy Image", in: second)
        try await wait("Front-window Copy Image finished") { secondModel.message.hasPrefix("Copied ") && NSPasteboard.general.data(forType: .pdf) != nil }
        try driver.require(model.message == otherMessage, "Copy Image reports on the front window only")
        let png = try requireValue(NSPasteboard.general.data(forType: .png), "Rendered PNG on the clipboard")
        try driver.require(png.starts(with: [137, 80, 78, 71]), "Copy Image wrote a PNG signature")
        try png.write(to: driver.output.appendingPathComponent("17-Copied-Front-Window-Image.png"))
        driver.window = second
        try driver.capture("17-Front-Window-Copy-Image")

        // Undo recency crosses operation domains, while content commands follow the front record.
        await model.open(id)
        let before = try await repository.record(id: id)
        model.selection = [id]
        try await key(2, command, in: first)
        try await key(36, in: try await sheet(first, "Duplicate for interleaved Undo"))
        try await closed(first)
        let copy = try requireValue(model.active, "Duplicate for interleaved Undo")
        await model.open(id)
        let draft = try await beginDraft(in: first)
        try await key(119, in: first)
        try await key(0, in: first)
        try driver.require(draft.hasChanges, "First window owns a changed draft")
        await secondModel.open(id)
        try await key(14, controlCommand, in: second)
        try await wait("Existing draft brings its owner to the front") { NSApp.keyWindow === first && self.windows.focusedModel === self.model }
        try driver.require(secondModel.dnaDraft == nil && model.dnaDraft === draft, "Edit DNA gives the record a single draft owner")
        driver.window = first
        try driver.capture("18-Existing-Draft-Focus")

        try await withAlert("Close this window with unsaved work?", choosing: "Cancel", capture: "19-Close-Window-Cancel") {
            self.driver.post(13, flags: self.shiftCommand)
        }
        try driver.require(first.isVisible && model.dnaDraft === draft, "Cancel Close Window preserves the existing DNA draft")
        try await withAlert("Quit with unsaved work?", choosing: "Cancel", capture: "20-Quit-Cancel") {
            self.driver.post(12, flags: self.command)
        }
        try driver.require(first.isVisible && second.isVisible && model.dnaDraft === draft && !model.library.terminating,
            "Cancel Quit preserves both windows and the draft")

        try await key(1, command, in: first)
        let review = try await sheet(first, "Draft review before interleaved Undo")
        try await wait("Interleaved draft review ready") { self.model.dnaReview?.canCommit == true }
        try await key(36, in: review)
        try await closed(first)
        try await committed(id, after: before, kind: .dnaEdit, bases: before.bases + "A")
        await secondModel.open(secondRecord)
        let secondBefore = try await repository.record(id: secondRecord)
        try await key(6, command, in: second)
        try await wait("Front window takes shared library creation Undo") { self.model.records.allSatisfy { $0.id != copy.id } && !self.model.busy }
        try driver.require(try await repository.record(id: copy.id).summary.deletedAt != nil, "Undo on unrelated front record takes the available library action")
        try await unchanged(secondBefore)
        try await key(6, command, in: first)
        try await wait("Content Undo refreshes first record") { self.model.active?.bases == before.bases && !self.model.busy }
        let undone = try await repository.record(id: id)
        try driver.require(try await repository.version(id: undone.versionID).kind == .undo && undone.features == before.features, "Undo on the reference appends an undo version and restores feature identities")
        try await key(6, shiftCommand, in: first)
        try await wait("Content Redo refreshes first record") { self.model.active?.bases == before.bases + "A" && !self.model.busy }
        let redone = try await repository.record(id: id)
        try driver.require(try await repository.version(id: redone.versionID).kind == .redo, "Shift-Command-Z appends redo")

        try await key(44, [.maskCommand, .maskAlternate], in: second)
        try await wait("Keyboard Shortcuts auxiliary window became key") { NSApp.keyWindow?.title == "Keyboard Shortcuts" }
        let auxiliary = try requireValue(NSApp.keyWindow, "Keyboard Shortcuts window")
        try driver.require(windows.focusedModel == nil, "Auxiliary window clears the repository command target")
        try await key(3, command, in: auxiliary)
        try await key(6, command, in: auxiliary)
        try await unchanged(secondBefore)
        try await unchanged(redone)
        try driver.require(!secondModel.motifState.visible && !model.motifState.visible, "Find and Undo cannot mutate repository windows from Help")
        auxiliary.performClose(nil)

        try await staleDraftAndNotes(id, in: first)
        try await verifySharedRestore(first: model, second: secondModel)
        await secondModel.open(secondRecord)
        model.location = "favorites"
        secondModel.location = "root"
        try await key(36, command, in: try await startPaste(">P5 Transient\nAGCTTATCAC\n", scratch: true, in: second))
        try await closed(second, model: secondModel)
        try driver.require(secondModel.scratchTabs.count == 1, "Relaunch fixture contains one in-memory scratch tab")
        let whileScratchIsActive = WorkspaceList.load(from: model.workspaceURL)
        try driver.require(whileScratchIsActive.windows == [model.workspaceState, secondModel.workspaceState]
            && whileScratchIsActive.windows[1].activeID == nil
            && Set(whileScratchIsActive.windows[1].tabIDs).isDisjoint(with: secondModel.scratchTabs.keys),
            "Workspace sidecar stores two ordered window states and excludes the active scratch ID")
        try await withAlert("Quit with unsaved work?", choosing: "Cancel") {
            self.driver.post(12, flags: self.command)
        }
        // Leave normal restoration state after discarding the transient tab through the workspace.
        try await withAlert("Save “P5 Transient” before closing it?", choosing: "Discard") {
            self.driver.post(13, flags: self.command)
        }
        try await wait("Transient test tab discarded") { secondModel.scratchTabs.isEmpty }
        await secondModel.open(secondRecord)
        let expected = WorkspaceList(windows: [model.workspaceState, secondModel.workspaceState])
        try driver.require(expected.windows.map(\.activeID) == [id, secondRecord], "Relaunch fixture has two different saved active records")
        try expected.save(to: driver.output.appendingPathComponent("Expected-Relaunch.json"))
    }

    func selectionAndGestureDelta(reference id: String, secondRecord: String, in first: NSWindow) async throws {
        let (secondModel, second, name) = try await openSecondWindow(recordID: secondRecord, in: first)
        try await optionDoubleClick(name, recordID: secondRecord, in: first, row: false)
        try await optionDoubleClick(name, recordID: secondRecord, in: first, row: true)
        // Only active peers displaying the same immutable version share coordinates.
        await model.open(id)
        secondModel.selectedBases = 1..<3
        model.selectedBases = 12..<18
        try driver.require(secondModel.selectedBases == 1..<3, "A different record keeps its local selection")
        await secondModel.open(id)
        try await wait("Same-version window adopts the selected bases") { secondModel.selectedBases == 12..<18 }
        let featureID = try requireValue(model.active?.features.first?.id, "Shared feature fixture")
        model.inspectorVisible = false
        secondModel.inspectorVisible = true
        secondModel.selectedFeatureID = featureID
        try await wait("Feature selection reaches both same-version windows") { self.model.selectedFeatureID == featureID }
        try driver.require(!model.inspectorVisible && secondModel.inspectorVisible, "Selection sharing leaves inspector state local")
        await secondModel.open(secondRecord)
        try driver.require(secondModel.selectedBases == 1..<3, "Switching back recalls that record's own selection")

        try await key(3, command, in: second)
        try driver.require(secondModel.motifState.visible && !model.motifState.visible, "Find state remains local after shared selection")
        model.location = "favorites"
        secondModel.location = "root"
        let expected = WorkspaceList(windows: [model.workspaceState, secondModel.workspaceState])
        try expected.save(to: driver.output.appendingPathComponent("Expected-Relaunch.json"))
        driver.window = second
        try driver.capture("27-Local-Window-State-After-Shared-Selection")
    }

    func optionDoubleClick(_ name: String, recordID: String, in window: NSWindow, row: Bool) async throws {
        let surface = row ? "saved library row" : "saved tab"
        model.browserVisible = row
        model.location = "all"
        await model.refresh()
        try await driver.focus(window)
        try await driver.pause()
        let location: NSPoint
        if row {
            let index = try requireValue(model.records.firstIndex { $0.id == recordID }, "Saved library row index")
            let table = try requireValue(driver.views(NSTableView.self, in: window).first {
                !$0.isHiddenOrHasHiddenAncestor && $0.numberOfRows == model.records.count
            }, "Mounted library table")
            table.scrollRowToVisible(index)
            let rect = table.convert(table.frameOfCell(atColumn: 0, row: index), to: nil)
            location = NSPoint(x: rect.midX, y: rect.midY)
        } else {
            let frame = try requireValue(tabFrame(name, in: window), "Mounted saved tab")
            location = NSPoint(x: frame.midX, y: frame.midY)
        }
        let previous = Set(libraryWorkspaces.map(ObjectIdentifier.init))
        for count in 1...2 {
            for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try requireValue(NSEvent.mouseEvent(with: kind, location: location, modifierFlags: .option,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: count, clickCount: count, pressure: 1), "Window-local Option click")
                NSApp.postEvent(event, atStart: false)
            }
            try await driver.pause(60)
        }
        try await wait("Double-click reaches the " + surface) { self.libraryWorkspaces.count > previous.count }
        let opened = try requireValue(libraryWorkspaces.first { !previous.contains(ObjectIdentifier($0)) }, "New gesture window")
        try await wait("Option-double-click on the \(surface) opened the chosen record") {
            opened.nativeWindow?.isVisible == true && opened.workspaceReady && opened.tabs.map(\.id) == [recordID]
        }
        opened.nativeWindow?.performClose(nil)
        try await wait("Gesture-created window closes cleanly") { self.libraryWorkspaces.count == previous.count }
    }

    func verifySharedRestore(first: AppModel, second: AppModel) async throws {
        let states = [first.workspaceState, second.workspaceState]
        let snapshots = try await [repository.record(id: requireValue(first.activeID, "Restore first record")),
                                   repository.record(id: requireValue(second.activeID, "Restore second record"))]
        let backup = try await repository.backup()
        let bytes = try Data(contentsOf: backup)
        for record in snapshots {
            _ = try await repository.setNotes(recordID: record.id, notes: "Temporary post-backup change", expectedCurrentVersionID: record.versionID)
        }
        // Supply the validated scratch backup path after the picker boundary.
        await first.restoreBackup(from: backup)
        try driver.require([first.workspaceState, second.workspaceState] == states, "Multi-window restore keeps each workspace's saved location and tabs")
        try driver.require(first.active?.versionID == snapshots[0].versionID && second.active?.versionID == snapshots[1].versionID,
            "Both mounted windows reload their records from the restored repository")
        try driver.require(try Data(contentsOf: backup) == bytes, "Whole-library restore preserves the input backup bytes")
        try driver.capture("23-Multi-Window-Restore")
    }

    func staleDraftAndNotes(_ id: String, in window: NSWindow) async throws {
        let before = try await repository.record(id: id)
        model.inspectorVisible = true
        let editor = try await notesEditor(in: window, containing: before.notes ?? "")
        try driver.require(window.makeFirstResponder(editor), "Focused Notes before the second writer")
        try await key(0, command, in: window)
        try await text("Keep this typed note", in: window)
        _ = try await repository.setNotes(recordID: id, notes: "New saved note", expectedCurrentVersionID: before.versionID)
        let newer = try await repository.record(id: id)
        try await press("Save", in: window)
        try await wait("Notes conflict surfaced") { self.model.recordNotesDrafts[id]?.conflictingNotes == true && !self.model.busy }
        try driver.require(model.recordNotesDrafts[id]?.text == "Keep this typed note", "Stale Notes save retains the exact typed text")
        try await unchanged(newer)
        try driver.capture("21-Stale-Notes")
        try await press("Revert", in: window)
        try await wait("Revert loads the newer saved notes") { self.model.recordNotesDrafts[id]?.text == newer.notes }
        model.inspectorVisible = false

        let draft = try await beginDraft(in: window)
        try await key(119, in: window)
        try await key(0, in: window)
        _ = try await repository.setTopology(recordID: id, to: .circular, expectedCurrentVersionID: newer.versionID)
        let moved = try await repository.record(id: id)
        try await key(1, command, in: window)
        try await wait("Stale draft review rejected") { !draft.isReviewing }
        try driver.require(model.dnaReview == nil && draft.hasChanges && model.dnaDraft === draft, "Stale DNA draft keeps its edits without opening a committable review")
        try await unchanged(moved)
        try driver.capture("22-Stale-DNA-Draft")
        if let error = window.attachedSheet { try await key(36, in: error); try await closed(window) }
        try await press("Discard", in: window)
        let discard = try await sheet(window, "Discard draft confirmation")
        let discardButton = try requireValue(driver.views(NSButton.self, in: discard).first { $0.title == "Discard" }, "Discard confirmation button")
        discardButton.performClick(nil)
        try await closed(window)
        try driver.require(model.dnaDraft == nil, "Explicit Discard exits Edit DNA without another version")
        try await unchanged(moved)
        await model.open(id)
    }

    var libraryWorkspaces: [AppModel] { model.library.workspaces }

    func verifyRelaunch() async throws {
        let expected = WorkspaceList.load(from: driver.output.deletingLastPathComponent().appendingPathComponent("Expected-Relaunch.json"))
        try driver.require(expected.windows.count == 2, "First run recorded two expected windows")
        try await wait("Two restored repository windows mounted") {
            self.libraryWorkspaces.count == 2 && self.libraryWorkspaces.allSatisfy { $0.nativeWindow?.isVisible == true && $0.workspaceReady }
        }
        let actual = libraryWorkspaces.map(\.workspaceState)
        try driver.require(actual == expected.windows && libraryWorkspaces.allSatisfy { $0.scratchTabs.isEmpty && $0.dnaDraft == nil }, "Relaunch restores each window's saved location, active record and tab order without transient drafts")
        for (index, workspace) in libraryWorkspaces.enumerated() {
            driver.window = workspace.nativeWindow
            try driver.capture("Restored-Window-\(index + 1)")
        }
    }

    func checkCopy(_ copy: DNARecord, of original: DNARecord, kind: RecordLink.Kind, fullHistory: Bool) async throws {
        let links = try await repository.recordLinks(recordID: copy.id)
        let copyIDs = Set(try await repository.versionIDs(recordID: copy.id))
        let originalHistory = try await repository.versionIDs(recordID: original.id)
        let originalIDs = Set(originalHistory)
        let linkedVersion = fullHistory ? originalHistory.first : original.versionID
        try driver.require(copy.id != original.id && copyIDs.isDisjoint(with: originalIDs)
            && copyIDs.count == (fullHistory ? originalIDs.count : 1)
            && Set(copy.features.map(\.id)).isDisjoint(with: original.features.map(\.id))
            && copy.features.map(\.rawLocation) == original.features.map(\.rawLocation)
            && copy.bases == original.bases && copy.notes == original.notes && copy.topology == original.topology,
            "\(kind.rawValue) gives fresh record/version/feature IDs and preserves the selected history and head content")
        let copySource = try await repository.originalSource(recordID: copy.id).bytes
        let originalSource = try await repository.originalSource(recordID: original.id).bytes
        try driver.require(links.contains { $0.kind == kind && $0.sourceRecordID == original.id && $0.sourceVersionID == linkedVersion }
            && copySource == originalSource,
            "\(kind.rawValue) links to the original record and version and preserves original source bytes")
    }

    func unchanged(_ expected: DNARecord) async throws {
        let current = try await repository.record(id: expected.id)
        try driver.require(current.versionID == expected.versionID && current.bases == expected.bases && current.features == expected.features
            && current.notes == expected.notes && current.topology == expected.topology, "Stored head unchanged for \(expected.summary.name)", quiet: true)
    }

    func committed(_ id: String, after previous: DNARecord, kind: RecordVersionKind, bases: String) async throws {
        let record = try await repository.record(id: id)
        let version = try await repository.version(id: record.versionID)
        let predecessor = try await repository.version(id: previous.versionID)
        try driver.require(version.predecessorID == previous.versionID && version.number == predecessor.number + 1
            && version.kind == kind && record.bases == bases, "\(kind.rawValue) appends one version with the expected DNA")
        if kind.changesDNA || kind == .setTopology {
            let operation = try await repository.versionOperation(versionID: version.id)
            try driver.require(operation?.kind == kind, "\(kind.rawValue) stores operation provenance")
            if case .dnaChange(let operation) = operation {
                if kind == .paste { try driver.require(operation.paste?.carried.count == 1, "Paste operation retains the carried-feature map") }
                if kind == .acceptChanges { try driver.require(operation.accepted != nil, "Accept Changes operation retains read provenance") }
            }
        }
    }

    func beginDraft(in window: NSWindow) async throws -> DNADraftSession {
        try await key(14, controlCommand, in: window)
        try await wait("Edit DNA canvas mounted") {
            self.model.dnaDraft?.baselineContent != nil && self.driver.views(DNADraftView.self, in: window).first != nil
        }
        let canvas = try requireValue(driver.views(DNADraftView.self, in: window).first, "Native DNA draft canvas")
        try driver.require(window.makeFirstResponder(canvas), "Draft canvas took native keyboard focus")
        return try requireValue(model.dnaDraft, "DNA draft")
    }

    func startPaste(_ value: String, scratch: Bool, in window: NSWindow) async throws -> NSWindow {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(value, forType: .string)
        try await key(45, scratch ? command : controlCommand, in: window)
        let shown = try await sheet(window, scratch ? "New Scratch Tab" : "Paste New Sequence")
        try await press("Paste from Clipboard", in: shown)
        try await driver.pause(350)
        return shown
    }

    func activateAccessibility() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "tell application \"System Events\" to get entire contents of first window of (first application process whose unix id is \(ProcessInfo.processInfo.processIdentifier))"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        await Task.detached { process.waitUntilExit() }.value
    }

    func libraryRecords() async throws -> [RecordSummary] {
        try await repository.records(matching: .init(scratchpad: .included))
    }

    func fixture(_ name: String, _ string: String) throws -> URL {
        let url = driver.output.appendingPathComponent(name)
        try Data(string.utf8).write(to: url)
        return url
    }

    func wait(_ message: String, _ condition: () -> Bool) async throws {
        try await driver.until(message, condition)
    }

    func requireValue<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw SeqDeckError.message(message) }
        return value
    }

    func key(_ code: UInt16, _ flags: CGEventFlags = [], in window: NSWindow) async throws {
        try await driver.key(code, flags: flags, to: window)
    }

    func text(_ text: String, in window: NSWindow) async throws {
        try driver.require(window.firstResponder is NSTextView, "Native text view is focused", quiet: true)
        let source = CGEventSource(stateID: .privateState)
        let characters = Array(text.utf16)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
            event?.keyboardSetUnicodeString(stringLength: characters.count, unicodeString: characters)
            event?.postToPid(ProcessInfo.processInfo.processIdentifier)
        }
        try await driver.pause()
    }

    func sheet(_ parent: NSWindow, _ name: String) async throws -> NSWindow {
        try await wait("\(name) mounted as a native sheet") { parent.attachedSheet?.isVisible == true }
        try await driver.pause()
        return try requireValue(parent.attachedSheet, name)
    }

    func closed(_ window: NSWindow, model target: AppModel? = nil) async throws {
        try await wait("Native sheet dismissed and writes settled") { window.attachedSheet == nil && !(target ?? self.model).busy }
        try await driver.pause()
    }

    func notesEditor(in window: NSWindow, containing text: String) async throws -> NSTextView {
        func find() -> NSTextView? {
            driver.views(NSTextView.self, in: window).first { $0.isEditable && !$0.isFieldEditor && !$0.isHiddenOrHasHiddenAncestor && $0.string == text }
        }
        try await wait("Notes text editor is mounted") { find() != nil }
        return try requireValue(find(), "Notes editor")
    }

    func menu(_ heading: String, _ title: String, in window: NSWindow) async throws {
        try await driver.focus(window)
        try await wait("Repository command window is focused") {
            NSApp.keyWindow === window && self.windows.focusedModel?.nativeWindow === window
        }
        try await driver.pause()
        try await driver.selectMenuItem(title, in: heading)
    }

    func button(_ title: String, in window: NSWindow) throws -> NSObject {
        try requireValue(driver.nodes(window).first {
            driver.label($0) == title && driver.attribute($0, "accessibilityRole") as? String == "AXButton"
        }, "Mounted button \(title)")
    }

    func press(_ title: String, in window: NSWindow) async throws {
        try await wait("Mounted button \(title) available") { (try? self.button(title, in: window)) != nil }
        try driver.press(title, in: window)
        try await driver.pause()
    }

    func perform(_ node: NSObject, action: String) throws {
        let selector = NSSelectorFromString(action)
        try driver.require(node.responds(to: selector), "Mounted control supports \(action)")
        typealias Action = @convention(c) (AnyObject, Selector) -> Bool
        let invoke = unsafeBitCast(node.method(for: selector), to: Action.self)
        try driver.require(invoke(node, selector), "Mounted control performed \(action)")
    }

    func click(_ label: String, in window: NSWindow) async throws {
        try await wait("Mounted control \(label) available") { self.driver.accessibilityFrame(label, in: window) != nil }
        let frame = try requireValue(driver.accessibilityFrame(label, in: window), "Accessibility frame for \(label): \(driver.nodes(window).map { driver.label($0) }.filter { !$0.isEmpty })")
        try mouse(in: window, location: NSPoint(x: frame.midX, y: frame.midY), right: false)
    }

    func mouse(in window: NSWindow, location: CGPoint, right: Bool) throws {
        for kind: NSEvent.EventType in right ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp] {
            let event = try requireValue(NSEvent.mouseEvent(with: kind, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1), "Native pointer event")
            window.sendEvent(event)
        }
    }

    func contextAction(_ title: String, on tab: String, in window: NSWindow, menuKey: UInt16? = nil) throws {
        let frame = try requireValue(tabFrame(tab, in: window), "Tab button frame for \(tab)")
        try trackMenuAction(title, menuKey: menuKey) {
            try mouse(in: window, location: NSPoint(x: frame.midX, y: frame.midY), right: true)
        }
    }

    func tabFrame(_ title: String, in window: NSWindow) -> NSRect? {
        driver.nodes(window).first {
            driver.label($0) == title && driver.attribute($0, "accessibilityRole") as? String == "AXButton"
        }.flatMap { accessibilityFrame(of: $0, in: window) }
    }

    func accessibilityFrame(of control: NSObject, in window: NSWindow) -> NSRect? {
        guard control.responds(to: NSSelectorFromString("accessibilityFrame")),
              let frame = (control.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue else { return nil }
        return window.convertFromScreen(frame)
    }

    func trackMenuAction(_ title: String, menuKey: UInt16? = nil, open: () throws -> Void) throws {
        let probe = ContextMenuProbe()
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [driver] notification in
            MainActor.assumeIsolated {
                guard let menu = notification.object as? NSMenu else { return }
                probe.menu = menu
                probe.item = menu.items.first { $0.title == title && $0.isEnabled }
                if let menuKey, probe.item != nil {
                    let choose = Timer(timeInterval: 0.15, repeats: false) { [driver] _ in
                        MainActor.assumeIsolated {
                            driver.post(menuKey)
                            let enter = Timer(timeInterval: 0.1, repeats: false) { [driver] _ in
                                MainActor.assumeIsolated { driver.post(36) }
                            }
                            RunLoop.main.add(enter, forMode: .eventTracking)
                        }
                    }
                    RunLoop.main.add(choose, forMode: .eventTracking)
                } else {
                    let cancel = Timer(timeInterval: 0.1, repeats: false) { _ in
                        MainActor.assumeIsolated { probe.menu?.cancelTracking() }
                    }
                    RunLoop.main.add(cancel, forMode: .eventTracking)
                }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try open()
        let menu = try requireValue(probe.menu, "Mounted context menu with \(title)")
        let item = try requireValue(probe.item, "Enabled context menu item \(title) among \(menu.items.map(\.title))")
        if menuKey == nil { menu.performActionForItem(at: menu.index(of: item)) }
        driver.evidence.append("Mounted menu dispatched \(title)")
    }

    func withAlert(_ title: String, choosing choice: String, capture: String? = nil, trigger: () throws -> Void) async throws {
        // NSAlert.runModal spins the AppKit modal run loop. A timer in that mode can inspect
        // the actual prompt and operate its native control while the initiating command waits.
        let probe = AlertProbe()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [driver] timer in
            MainActor.assumeIsolated {
                guard let modal = NSApp.modalWindow, modal.isVisible,
                      let button = driver.views(NSButton.self, in: modal).first(where: { $0.title == choice }),
                      driver.views(NSTextField.self, in: modal).contains(where: { $0.stringValue == title }) else { return }
                timer.invalidate()
                if let capture { try? driver.capture(capture) }
                probe.handled = true
                button.performClick(nil)
            }
        }
        defer { timer.invalidate() }
        RunLoop.main.add(timer, forMode: .modalPanel)
        RunLoop.main.add(timer, forMode: .default)
        try trigger()
        try await wait("Native alert ‘\(title)’ selected ‘\(choice)’") { probe.handled }
        try await driver.pause()
    }

    @MainActor private final class AlertProbe { var handled = false }
    @MainActor private final class ContextMenuProbe {
        var menu: NSMenu?
        var item: NSMenuItem?
    }
}

private enum Phase5Fixture {
    static let reference = bases(seed: 314, count: 240)
    static let donor = bases(seed: 794, count: 120)

    static func bases(seed: UInt64, count: Int) -> String {
        var state = seed
        let alphabet = Array("ACGT".utf8)
        let bytes = (0..<count).map { _ -> UInt8 in
            state = state &* 6364136223846793005 &+ 1
            return alphabet[Int(state >> 33) % alphabet.count]
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func genBank(_ name: String, bases: String, topology: String, feature: String) -> String {
        """
        LOCUS       \(name.replacingOccurrences(of: " ", with: "_"))                 \(bases.count) bp    DNA     \(topology)
        DEFINITION  \(name).
        ACCESSION   SYNTHETIC
        VERSION     SYNTHETIC.1
        FEATURES             Location/Qualifiers
             misc_feature    \(feature)
                             /label="Synthetic marker"
        ORIGIN
                1 \(bases.lowercased())
        //

        """
    }

    static func mutate(_ string: String, at index: Int) -> String {
        var bases = Array(string.utf8)
        bases[index] = bases[index] == 65 ? 67 : 65
        return String(decoding: bases, as: UTF8.self)
    }
}
#endif
