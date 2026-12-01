#if DEBUG
import AppKit
import SeqDeckCore

/// Checks annotation editing, analysis and library organization in an isolated repository.
/// Captures both appearances at standard and narrow window sizes and checks that each tested edit
/// is one version and one Undo step through `Repository`. `--verify-favorites` is the
/// relaunch half. Does not replace OS-level pointer testing of menus and popovers.
extension AppModel {
    func runPhase3Acceptance() async {
        let arguments = CommandLine.arguments
        guard Self.isHarnessRun, let index = arguments.firstIndex(of: "--phase3-acceptance"), arguments.count > index + 1 else { return }
        let output = URL(fileURLWithPath: arguments[index + 1])
        let relaunch = arguments.contains("--verify-favorites")
        let report = output.appendingPathComponent(relaunch ? "relaunch-result.txt" : "result.txt")
        let expectedFavorites = libraryDirectory.appendingPathComponent("expected-favorites.txt")
        var evidence = [String](), shots = [String]()
        func require(_ value: Bool, _ message: String) throws { if !value { throw SeqDeckError.message(message) }; evidence.append(message) }
        func pause(_ milliseconds: Int = 300) async throws { try await Task.sleep(for: .milliseconds(milliseconds)) }
        func settle(_ message: String, _ condition: () -> Bool) async throws {
            for _ in 0..<240 where !condition() { try await Task.sleep(for: .milliseconds(25)) }
            try require(condition(), message)
        }
        func descendants(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(descendants) }
        let mainWindow = NSApp.windows.first { $0.isVisible && $0.sheetParent == nil }
        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            guard let repository, let window = mainWindow else { throw SeqDeckError.message("No isolated repository or window") }
            // Favorites are a per-library display preference: never the standard (daily) domain.
            func favoritesInStandardDomain() -> Bool { UserDefaults.standard.dictionaryRepresentation().keys.contains { $0.hasPrefix("favorites:") } }
            if relaunch {
                let expected = Set(try String(contentsOf: expectedFavorites, encoding: .utf8).split(separator: "\n").map(String.init))
                try require(!expected.isEmpty && favorites == expected, "Favorites survive a process relaunch in the isolated library")
                try require(libraryPreferences !== UserDefaults.standard && !favoritesInStandardDomain(), "Favorites are stored in the isolated library suite, not the standard defaults domain")
                location = "favorites"; globalSearch = false; search = ""; browserVisible = true
                await refresh()
                try await settle("Favorites sidebar lists exactly the relaunched favorites") { Set(records.map(\.id)) == expected && favoriteCount == expected.count }
                window.setContentSize(NSSize(width: 1400, height: 900)); appearance = .light
                try await pause(500)
                try phase3Capture(window, to: output.appendingPathComponent("26-Favorites-Relaunch-Light-standard.png"))
                try Data(("PASS: Phase 3 relaunch\n" + evidence.joined(separator: "\n") + "\n").utf8).write(to: report)
                NSApp.terminate(nil); return
            }
            guard try await repository.records().isEmpty else { throw SeqDeckError.message("Requires an empty isolated repository") }
            // Default display and pane preferences, never values left by earlier runs.
            for key in ViewSetting.all { UserDefaults.standard.removeObject(forKey: key) }

            // MARK: Fixtures
            let directory = libraryDirectory
            var urls = [URL]()
            for (name, text) in Phase3Fixture.files() {
                let url = directory.appendingPathComponent(name)
                try Data(text.utf8).write(to: url); urls.append(url)
            }
            await importURLs(urls, destination: nil)
            let all = try await repository.records()
            guard all.count == 4, let plasmid = all.first(where: { $0.name == "pP3-ORF" }), let donor = all.first(where: { $0.name == "pDonor" }),
                  let origin = all.first(where: { $0.name == "pOrigin-motif" }), let linear = all.first(where: { $0.name == "lin-ends" }) else {
                throw SeqDeckError.message(error ?? "Fixture import failed")
            }
            var baseline = [String: (bases: String, source: Data)]()
            for summary in all {
                baseline[summary.id] = (try await repository.record(id: summary.id).bases, try await repository.originalSource(recordID: summary.id).bytes)
            }
            func requireIntact(_ step: String) async throws {
                for (id, value) in baseline {
                    let record = try await repository.record(id: id)
                    guard record.bases == value.bases, try await repository.originalSource(recordID: id).bytes == value.source else {
                        throw SeqDeckError.message("DNA or original import changed \(step): \(record.summary.name)")
                    }
                }
                evidence.append("DNA and original import bytes unchanged \(step)")
            }
            func versions(_ id: String = plasmid.id) async throws -> [VersionSummary] { try await repository.versionSummaries(recordID: id) }
            func undoName() async throws -> String? { try await repository.annotationUndoState(recordID: plasmid.id).undo }
            /// Version count and the top annotation Undo title: one step adds one version under one name.
            func step() async throws -> (versions: Int, undo: String?) { (try await versions().count, try await undoName()) }
            func current() async throws -> DNARecord { try await repository.record(id: plasmid.id) }
            func feature(_ label: String) throws -> SequenceFeature {
                guard let found = active?.features.first(where: { $0.displayLabel == label }) else { throw SeqDeckError.message("No feature “\(label)”") }
                return found
            }
            func idle() async throws { try await settle("Model finished its write") { !busy } }
            await open(plasmid.id)
            selection = []
            try require(active?.id == plasmid.id && active?.topology == .circular && active?.summary.length == 1500, "Opened circular 1,500 bp fixture with an origin-crossing ORF")
            browserVisible = false; inspectorVisible = false; digestsVisible = false
            window.setContentSize(NSSize(width: 1400, height: 900)); window.makeKeyAndOrderFront(nil)
            try await pause(400)

            // Screenshots: every surface in Light and Dark at 1400×900 and 1000×760.
            let sizes = [("standard", NSSize(width: 1400, height: 900)), ("narrow", NSSize(width: 1000, height: 760))]
            func shoot(_ name: String, of target: NSWindow? = nil, resize: Bool = true) async throws {
                for (sizeName, size) in resize ? sizes : [sizes[0]] {
                    if resize { window.setContentSize(size) }
                    for theme in [AppAppearance.light, .dark] {
                        appearance = theme
                        if window.attachedSheet == nil, let selected = sequenceSelection { chooseSequence(selected, reveal: true) }
                        try await pause(450)
                        let file = "\(name)-\(theme.rawValue)-\(sizeName).png"
                        try phase3Capture(target ?? window, to: output.appendingPathComponent(file))
                        shots.append(file)
                        print("Captured \(file)")
                        var overlay = window.attachedSheet
                        while let shown = overlay {
                            try require(window.frame.insetBy(dx: -1, dy: -1).contains(shown.frame), "\(file): sheet fits inside the window")
                            overlay = shown.attachedSheet
                        }
                    }
                }
                window.setContentSize(sizes[0].1); appearance = .light
                try await pause(250)
            }
            func canvas() throws -> NucleotideView {
                guard let root = window.contentView, let view = descendants(root).compactMap({ $0 as? NucleotideView }).first else { throw SeqDeckError.message("No sequence canvas") }
                return view
            }
            func nativeKey(_ key: UInt16, flags: CGEventFlags = [], to target: NSWindow) async throws {
                // Activation is cooperative. If another app keeps the keyboard, bring this
                // isolated process forward through System Events, as the native Undo check does.
                for attempt in 0..<400 where !NSApp.isActive || NSApp.keyWindow !== target {
                    if attempt % 10 == 0 { NSApp.activate(ignoringOtherApps: true); target.makeKeyAndOrderFront(nil) }
                    if attempt % 50 == 25 && !NSApp.isActive {
                        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                        process.arguments = ["-e", "tell application \"System Events\" to set frontmost of (first application process whose unix id is \(ProcessInfo.processInfo.processIdentifier)) to true"]
                        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
                        try process.run(); await Task.detached { process.waitUntilExit() }.value
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                guard NSApp.isActive, NSApp.keyWindow === target else {
                    throw SeqDeckError.message("Window did not become key for native keyboard input (active \(NSApp.isActive), key \(NSApp.keyWindow.map { "\($0.className) “\($0.title)” sheet=\($0.sheetParent != nil)" } ?? "none"), wanted \(target.className) canBecomeKey \(target.canBecomeKey) visible \(target.isVisible) frame \(target.frame); key frame \(NSApp.keyWindow?.frame ?? .zero) keyParentIsTargetParent \(NSApp.keyWindow?.sheetParent === target.sheetParent) keyIsTargetParent \(NSApp.keyWindow === target.sheetParent) targetAttached \(target.attachedSheet != nil))")
                }
                guard let source = CGEventSource(stateID: .privateState),
                      let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { throw SeqDeckError.message("No native key events") }
                var receivedDown = false, receivedUp = false
                guard let monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp], handler: { event in
                    if event.keyCode == key {
                        if event.type == .keyDown { receivedDown = true }
                        if event.type == .keyUp { receivedUp = true }
                    }
                    return event
                }) else { throw SeqDeckError.message("Cannot observe native keyboard delivery") }
                defer { NSEvent.removeMonitor(monitor) }
                down.flags = flags; up.flags = flags
                down.postToPid(ProcessInfo.processInfo.processIdentifier); up.postToPid(ProcessInfo.processInfo.processIdentifier)
                for _ in 0..<100 where !receivedDown || !receivedUp { try await pause(20) }
                try require(receivedDown && receivedUp, "Native key \(key) down/up delivered to the isolated process")
                try await pause(350)
            }
            func focusCanvas() async throws {
                window.makeKeyAndOrderFront(nil)
                try require(window.makeFirstResponder(try canvas()), "Sequence canvas takes keyboard focus")
                try await pause(150)
            }
            func sheet() async throws -> NSWindow {
                for _ in 0..<120 where window.attachedSheet == nil { try await Task.sleep(for: .milliseconds(25)) }
                guard let sheet = window.attachedSheet else { throw SeqDeckError.message("Expected sheet did not open") }
                try await pause(300)
                return sheet
            }
            func sheetClosed() async throws {
                for _ in 0..<120 where window.attachedSheet != nil || busy { try await Task.sleep(for: .milliseconds(25)) }
                try require(window.attachedSheet == nil, "Sheet closed")
            }

            // MARK: Settings ▸ Colors
            UserDefaults.standard.set("misc_feature=#E58BC0", forKey: FeatureTypeColors.key)
            try await nativeKey(43, flags: .maskCommand, to: window) // ⌘, uses the actual Settings menu
            try await settle("Settings window opened through its native shortcut") { NSApp.windows.contains { $0.isVisible && $0 !== window && $0.sheetParent == nil && !$0.className.contains("Popover") } }
            guard let settings = NSApp.windows.first(where: { $0.isVisible && $0 !== window && $0.sheetParent == nil && !$0.className.contains("Popover") }) else { throw SeqDeckError.message("Settings window did not open") }
            func tabController(_ controller: NSViewController?) -> NSTabViewController? {
                guard let controller else { return nil }
                return (controller as? NSTabViewController) ?? controller.children.lazy.compactMap(tabController).first
            }
            if let tabs = tabController(settings.contentViewController), tabs.tabViewItems.count == 4 { tabs.selectedTabViewItemIndex = 3 }
            else if let root = settings.contentView, let tabs = descendants(root).compactMap({ $0 as? NSTabView }).first(where: { $0.numberOfTabViewItems == 4 }) { tabs.selectTabViewItem(at: 3) }
            else if let item = settings.toolbar?.items.first(where: { $0.label == "Colors" }), let action = item.action {
                settings.toolbar?.selectedItemIdentifier = item.itemIdentifier
                NSApp.sendAction(action, to: item.target, from: item)
            } else { throw SeqDeckError.message("Settings has no Colors tab") }
            try await pause(400)
            guard let root = settings.contentView else { throw SeqDeckError.message("Settings has no content") }
            try require(descendants(root).contains { $0 is NSColorWell }, "Settings ▸ Colors shows native feature color wells")
            try await shoot("25-Settings-Colors", of: settings)
            settings.close()
            UserDefaults.standard.removeObject(forKey: FeatureTypeColors.key)


            // MARK: ORFs
            UserDefaults.standard.set(true, forKey: ViewSetting.showORFs)
            try await settle("ORF finder ran off the main thread") { orfResults[plasmid.id]?.ready == true }
            let orfs = orfResults[plasmid.id]!.orfs
            guard let crossing = orfs.first(where: { !$0.reverse && $0.start == 1350 }), let reverse = orfs.first(where: \.reverse) else { throw SeqDeckError.message("Designed ORFs not found: \(orfs.map(\.id))") }
            try require(orfs.count == 2 && crossing.count == 423 && crossing.aminoAcids == 140 && reverse.aminoAcids == 99 && reverse.start == 600,
                        "ORF finder: 140 aa ORF from base 1,351 across the origin to base 273, and a 99 aa reverse ORF")
            for (number, mode) in [("01", SequenceViewMode.sequence), ("02", .linear), ("03", .plasmid)] {
                activeViewMode = mode
                try await shoot("\(number)-ORF-\(mode.rawValue.replacingOccurrences(of: " ", with: "-"))")
            }
            activeViewMode = .sequence
            orfListVisible = true
            try await shoot("04-ORF-List-Popover")
            orfListVisible = false; try await pause()

            // Annotate ORF as CDS: one CDS with a derived /translation and one Undo step.
            let beforeORF = try await current(), versionsBeforeORF = try await versions().count
            performAnalysis(.annotateORF(crossing))
            let orfSheet = try await sheet()
            try await shoot("05-ORF-Annotate-Sheet")
            try await nativeKey(36, to: orfSheet)
            try await sheetClosed(); try await idle()
            let annotated = try await current()
            guard let cds = annotated.features.first(where: { !beforeORF.features.map(\.id).contains($0.id) }) else { throw SeqDeckError.message("Annotate ORF added nothing") }
            try require(annotated.features.count == beforeORF.features.count + 1 && cds.type == "CDS" && cds.rawLocation == "join(1351..1500,1..273)",
                        "Return in the sheet annotates the ORF as one CDS across the origin")
            try require(cds.values("translation") == [crossing.protein] && cds.values("transl_table") == ["1"], "New CDS carries the DNA-derived /translation")
            let orfStep = try await step()
            try require(orfStep.versions == versionsBeforeORF + 1 && orfStep.undo == ORFAnnotation.undoName, "Annotate ORF is one version and one Undo step")
            await undoAnnotation()
            try require(try await current().features == beforeORF.features, "One Undo removes the ORF annotation")
            await undoAnnotation(redo: true)
            try require(try await current().features.map(\.id) == annotated.features.map(\.id), "Redo restores the ORF annotation")
            UserDefaults.standard.set(false, forKey: ViewSetting.showORFs)
            try await requireIntact("after ORF annotation")

            // MARK: Translation
            UserDefaults.standard.set(FrameTranslationMode.all.rawValue, forKey: ViewSetting.frameTranslation)
            selectedBases = nil
            try await shoot("06-Translation-All-Six-Frames")
            UserDefaults.standard.set(FrameTranslationMode.selection.rawValue, forKey: ViewSetting.frameTranslation)
            selectedBases = 1380..<1440
            try await shoot("07-Translation-Selection")
            UserDefaults.standard.removeObject(forKey: ViewSetting.frameTranslation)

            // MARK: Selection handles and boundary mode
            selectedBases = 180..<260
            try await shoot("08-Selection-Handles-Sequence")
            activeViewMode = .linear
            try await shoot("09-Selection-Handles-Linear")
            activeViewMode = .sequence
            let resizable = try feature("Resizable region")
            chooseFeature(resizable.id)
            inspectorVisible = false
            toggleBoundaryEditing()
            try require(boundaryEditingOn, "⌥⌘J mode turns on for the selected feature")
            try await shoot("10-Boundary-Mode-Sequence")
            activeViewMode = .plasmid
            try await shoot("11-Boundary-Mode-Plasmid")
            activeViewMode = .sequence; try await pause()
            // A native drag of the end grip, ten bases to the right.
            let versionsBeforeResize = try await versions().count
            let nucleotides = try canvas()
            guard let end = nucleotides.directBond(470, closing: true), let bar = nucleotides.directTrack(resizable.id, row: end.row, base: 469),
                  let a = nucleotides.basePoint(469), let b = nucleotides.basePoint(470) else { throw SeqDeckError.message("No boundary grip geometry") }
            let grip = CGPoint(x: end.x, y: bar.midY), target = CGPoint(x: end.x + 10 * (b.x - a.x), y: bar.midY)
            nucleotides.scrollToVisible(CGRect(x: grip.x, y: grip.y - 60, width: 1, height: 120))
            func mouse(_ type: NSEvent.EventType, _ point: CGPoint) throws {
                guard let event = NSEvent.mouseEvent(with: type, location: nucleotides.convert(point, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else { throw SeqDeckError.message("No mouse event") }
                switch type {
                case .leftMouseDown: nucleotides.mouseDown(with: event)
                case .leftMouseDragged: nucleotides.mouseDragged(with: event)
                default: nucleotides.mouseUp(with: event)
                }
            }
            try mouse(.leftMouseDown, grip)
            for step in 1...5 { try mouse(.leftMouseDragged, CGPoint(x: grip.x + (target.x - grip.x) * CGFloat(step) / 5, y: grip.y)) }
            try mouse(.leftMouseUp, target)
            try await settle("Boundary drag committed") { active?.features.first { $0.id == resizable.id }?.rawLocation != resizable.rawLocation }
            try await idle()
            let resized = try await current()
            try require(resized.features.first { $0.id == resizable.id }?.rawLocation == "401..480", "Native end-grip drag resizes 401..470 to 401..480")
            let resizeStep = try await step()
            try require(resizeStep.versions == versionsBeforeResize + 1 && resizeStep.undo == "Resize Resizable region", "Boundary resize is one “Resize …” version")
            await undoAnnotation()
            try require(try await current().features.first { $0.id == resizable.id } == resizable, "Undo reverts the resize exactly")
            toggleBoundaryEditing()
            try require(!boundaryEditing, "⌥⌘J mode turns off")
            try await requireIntact("after boundary resize")

            // MARK: Annotation editor
            let split = try feature("Split element")
            try require(split.rawLocation == "complement(join(1001..1040,1061..1100,1121..1160))" && split.location.segments.count == 3, "Fixture has a three-part complement(join(...)) feature")
            chooseFeature(split.id); inspectorVisible = false
            editAnnotation()
            let editor = try await sheet()
            try await shoot("12-Annotation-Editor")
            if let root = editor.contentView, let scroll = descendants(root).compactMap({ $0 as? NSScrollView }).max(by: { $0.documentView?.frame.height ?? 0 < $1.documentView?.frame.height ?? 0 }),
               let document = scroll.documentView {
                document.scroll(NSPoint(x: 0, y: document.isFlipped ? max(0, document.frame.height - scroll.contentSize.height) : 0))
                try await shoot("13-Annotation-Editor-Qualifiers")
            }
            try await nativeKey(53, to: editor)
            try await sheetClosed()
            let unsaved = try await current().features.first { $0.id == split.id }
            try require(annotationEditor == nil && unsaved == split, "Escape cancels the editor without saving")

            // MARK: Feature table bulk operations
            featureTableVisible = true; inspectorVisible = false
            try await pause(500)
            let bulk = try ["Bulk A", "Bulk B", "Bulk C"].map { try feature($0).id }
            let order = FeatureTablePanel.shownRows(FeatureTablePanel.rows(for: active!), search: "", sort: [KeyPathComparator(\FeatureTablePanel.FeatureRow.start)]).map(\.id)
            guard let root = window.contentView, let table = descendants(root).compactMap({ $0 as? NSTableView }).first(where: { $0.numberOfRows == order.count }) else { throw SeqDeckError.message("No feature table") }
            table.selectRowIndexes(IndexSet(bulk.compactMap { order.firstIndex(of: $0) }), byExtendingSelection: false)
            try await settle("Feature table multi-selection reaches the model") { featureTableSelection == Set(bulk) }
            try await shoot("14-Feature-Table-Bulk-Selection")
            let beforeBulk = try await current(), versionsBeforeBulk = try await versions().count
            deleteFeatures(featureTableSelection, recordID: plasmid.id)
            try await settle("Bulk delete committed") { active?.features.count == beforeBulk.features.count - 3 }
            try await idle()
            let bulkStep = try await step()
            try require(bulkStep.versions == versionsBeforeBulk + 1 && bulkStep.undo == "Delete 3 Features", "Bulk delete of 3 features is one version named “Delete 3 Features”")
            await undoAnnotation()
            try require(try await current().features == beforeBulk.features, "One Undo restores all three deleted features")
            featureTableVisible = false
            try await requireIntact("after bulk delete")

            // MARK: Inspector analysis
            inspectorVisible = true
            let repB = try feature("repB")
            chooseFeature(repB.id)
            guard case .available(let protein, _)? = SelectionAnalysis.protein(repB, dna: sequenceBytes) else { throw SeqDeckError.message("No CDS protein readout") }
            try require(protein.length == 99 && protein.molecularWeight > 9000 && protein.isoelectricPoint > 3 && protein.isoelectricPoint < 13, "CDS readout: 99 aa, molecular weight, pI and ε280")
            try await shoot("15-Inspector-CDS-Analysis")
            selectedBases = 700..<720
            guard case .celsius(let tm, _) = SelectionAnalysis.meltingTemperature(sequenceSelection!, dna: sequenceBytes) else { throw SeqDeckError.message("No Tm for a 20 bp selection") }
            try require(tm > 30 && tm < 90, "Tm for a 20 bp selection: \(String(format: "%.1f", tm)) °C")
            try await shoot("16-Inspector-Tm-20bp")

            // MARK: Library Undo by recency
            selectedBases = nil
            let recolorBefore = try await current()
            try await commitFeatureList(recordID: plasmid.id, name: "Recolor Feature", selecting: nil) { try AnnotationBulk.recoloring([resizable.id], color: "#D65450", in: $0) }
            await renameRecord(id: plasmid.id, name: "pP3-ORF renamed")
            try require(try await repository.record(id: plasmid.id).summary.name == "pP3-ORF renamed", "Rename after an annotation edit")
            try await focusCanvas()
            try await nativeKey(6, flags: .maskCommand, to: window)
            try await settle("⌘Z reached the library journal") { active?.summary.name == "pP3-ORF" && !busy }
            let afterFirstUndo = try await current()
            try require(afterFirstUndo.summary.name == "pP3-ORF" && afterFirstUndo.features != recolorBefore.features, "⌘Z undoes the newer rename first")
            try await focusCanvas()
            try await nativeKey(6, flags: .maskCommand, to: window)
            try await settle("Second ⌘Z reached the annotation history") { active?.features == recolorBefore.features && !busy }
            let afterSecondUndo = try await current()
            try require(afterSecondUndo.features == recolorBefore.features && afterSecondUndo.summary.name == "pP3-ORF", "⌘Z then undoes the older annotation edit")

            // MARK: Annotate from My Library
            inspectorVisible = false
            let beforeLibrary = try await current(), versionsBeforeLibrary = try await versions().count
            annotateFromLibrary()
            let review = try await sheet()
            try await settle("Library features matched") { if case .review? = libraryAnnotation?.phase { return true }; return false }
            let proposals = libraryAnnotation?.proposals ?? []
            try require(proposals.count == 2 && proposals.contains { $0.feature.displayLabel == "T7 promoter" && !$0.reverse && $0.start == 480 }
                        && proposals.contains { $0.feature.displayLabel == "lac operator" && $0.reverse && $0.start == 1240 },
                        "Annotate from My Library proposes the shared T7 promoter (+) and lac operator (−)")
            try await shoot("17-Annotate-From-Library-Review")
            try await nativeKey(36, to: review)
            try await sheetClosed(); try await idle()
            let libraryStep = try await step(), withLibrary = try await current()
            try require(withLibrary.features.count == beforeLibrary.features.count + 2 && libraryStep.versions == versionsBeforeLibrary + 1
                        && libraryStep.undo == "Annotate from Library", "Reviewed library features are added as one version and one Undo step")
            await undoAnnotation()
            try require(try await current().features == beforeLibrary.features, "One Undo removes both library features")
            await undoAnnotation(redo: true)
            try await requireIntact("after Annotate from My Library")

            // MARK: Record History
            let history = try await versions()
            guard let libraryVersion = history.last(where: { $0.kind == .annotation && $0.featureCount == beforeLibrary.features.count + 2 }),
                  let restoreSource = history.first(where: { $0.number == libraryVersion.number - 1 }) else { throw SeqDeckError.message("No library annotation version") }
            showRecordHistory()
            let historySheet = try await sheet()
            guard let historyRoot = historySheet.contentView, let versionTable = descendants(historyRoot).compactMap({ $0 as? NSTableView }).first else { throw SeqDeckError.message("No version table") }
            try await settle("History lists every version") { versionTable.numberOfRows == history.count }
            // Native keyboard: ↓ from the current (newest) version to the library version, then
            // Return, the table's primary action (as a double-click), opens its snapshot.
            try require(versionTable.selectedRow == 0 && historySheet.makeFirstResponder(versionTable), "History opens on the current version; the table takes keyboard focus")
            for _ in 0..<(history.count - libraryVersion.number) { try await nativeKey(125, to: historySheet) }
            try require(versionTable.selectedRow == history.count - libraryVersion.number, "↓ selects version \(libraryVersion.number), whose diff lists the two added features")
            try await shoot("18-Record-History-Diff")
            historySheet.makeFirstResponder(versionTable)
            try await nativeKey(36, to: historySheet)
            for _ in 0..<120 where historySheet.attachedSheet == nil { try await Task.sleep(for: .milliseconds(25)) }
            guard let snapshot = historySheet.attachedSheet else { throw SeqDeckError.message("Return on a version did not open its read-only snapshot") }
            try await pause(400)
            evidence.append("Return on a version opens its read-only snapshot")
            try await shoot("19-Record-History-Snapshot")
            let responder = snapshot.firstResponder?.className ?? "none"
            try await nativeKey(53, to: snapshot)
            for _ in 0..<120 where historySheet.attachedSheet != nil { try await Task.sleep(for: .milliseconds(25)) }
            try require(historySheet.attachedSheet == nil, "Escape closes the read-only snapshot (first responder \(responder))")
            try await nativeKey(53, to: historySheet)
            try await sheetClosed()
            var contents = [String: String]()
            for summary in history { contents[summary.id] = try await repository.version(id: summary.id).contentSHA256 }
            let currentVersion = history.last!
            let restored = try await restoreVersion(recordID: plasmid.id, source: restoreSource, expectedCurrentVersionID: currentVersion.id)
            let afterRestore = try await versions()
            try require(afterRestore.count == history.count + 1 && Array(afterRestore.prefix(history.count)) == history
                        && afterRestore.last?.id == restored && afterRestore.last?.kind == .restore && afterRestore.last?.originVersionID == restoreSource.id,
                        "Restore as New Version appends one “restore” version")
            for summary in history { guard try await repository.version(id: summary.id).contentSHA256 == contents[summary.id] else { throw SeqDeckError.message("Restore changed version \(summary.number)") } }
            try require(try await repository.version(id: restored).contentSHA256 == contents[restoreSource.id], "Every earlier version is unchanged and the new one matches its source")
            try await requireIntact("after history restore")

            // MARK: Library organization
            browserVisible = true; inspectorVisible = false
            toggleFavorites([plasmid.id, donor.id])
            location = "favorites"
            await refresh()
            try await settle("Favorites location lists the two favorites") { Set(records.map(\.id)) == [plasmid.id, donor.id] && favoriteCount == 2 }
            try require(libraryPreferences !== UserDefaults.standard && !favoritesInStandardDomain(), "Favorites are written to the isolated library suite only")
            try [plasmid.id, donor.id].sorted().joined(separator: "\n").write(to: expectedFavorites, atomically: true, encoding: .utf8)
            try await shoot("20-Favorites-Sidebar")

            location = "all"
            searchScope = .sequence; search = Phase3Fixture.motif
            await refresh()
            try await settle("DNA scope search finished") { !sequenceSearchRunning && !sequenceMatches.isEmpty }
            try require(sequenceMatches == [plasmid.id: 2, origin.id: 1], "DNA search: 2 hits (+ and −) in pP3-ORF, 1 across the pOrigin-motif origin, none across linear ends: \(sequenceMatches)")
            let forwardOnly = try await repository.searchLibrarySequence(Array(Phase3Fixture.motif.utf8), options: PatternOptions(strands: .forward), in: LibraryQuery())
            let reverseOnly = try await repository.searchLibrarySequence(Array(Phase3Fixture.motif.utf8), options: PatternOptions(strands: .reverse), in: LibraryQuery())
            try require(Dictionary(uniqueKeysWithValues: forwardOnly.map { ($0.id, $0.hits) }) == [plasmid.id: 1, origin.id: 1]
                        && Dictionary(uniqueKeysWithValues: reverseOnly.map { ($0.id, $0.hits) }) == [plasmid.id: 1], "Strand-limited DNA search counts each orientation once")
            try await shoot("21-Library-DNA-Search-Hits")
            search = ""; searchScope = .names
            libraryFilters.topology = .circular; libraryFilters.minimumLength = 300
            await refresh()
            try await settle("Filters narrow the listing") { Set(records.map(\.id)) == [plasmid.id, donor.id] }
            try await shoot("22-Library-Filters-Row")
            if let filterButton = phase3Button(in: window, where: { _, help in help.hasPrefix("Filters: ") }) {
                _ = filterButton.accessibilityPerformPress()
                try await pause(400)
                try await shoot("23-Library-Filters-Popover")
                window.makeKeyAndOrderFront(nil)
                for popover in NSApp.windows where popover.className.contains("Popover") { popover.close() }
                try await pause(300)
            } else { evidence.append("Filter popover button not reachable in-process; active-filter row captured instead") }
            libraryFilters = LibraryFilters()
            await refresh()

            // Bulk Rename: typed into the native fields, applied with Return, one Undo step.
            selection = [donor.id, origin.id, linear.id]
            try await pause()
            promptBulkRename(selection)
            let rename = try await sheet()
            func type(_ text: String, intoFieldWithPlaceholder placeholder: String) async throws {
                guard let root = rename.contentView, let field = descendants(root).compactMap({ $0 as? NSTextField }).first(where: { $0.placeholderString == placeholder }) else { throw SeqDeckError.message("No “\(placeholder)” field") }
                rename.makeFirstResponder(field); try await pause(150)
                guard rename.firstResponder is NSTextView else { throw SeqDeckError.message("No field editor for “\(placeholder)”") }
                // Real key events, one character each, through the field editor.
                guard let source = CGEventSource(stateID: .privateState) else { throw SeqDeckError.message("No native key events") }
                for character in text.utf16 {
                    for down in [true, false] {
                        guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                        event.keyboardSetUnicodeString(stringLength: 1, unicodeString: [character])
                        event.postToPid(ProcessInfo.processInfo.processIdentifier)
                    }
                    try await pause(40)
                }
                try await pause(200)
                try require((rename.firstResponder as? NSTextView)?.string == text, "Typed “\(text)” into “\(placeholder)”")
            }
            try await type("p", intoFieldWithPlaceholder: "Text to find")
            try await type("plasmid-", intoFieldWithPlaceholder: "Replacement (may be empty)")
            try await shoot("24-Bulk-Rename-Preview")
            try await nativeKey(36, to: rename)
            try await sheetClosed(); try await idle()
            let names = try await repository.records().reduce(into: [String: String]()) { $0[$1.id] = $1.name }
            try require(names[donor.id] == "plasmid-Donor" && names[origin.id] == "plasmid-Origin-motif" && names[linear.id] == "lin-ends", "Bulk Rename changes the two matching names and leaves the third: \(names.values.sorted())")
            try require(undoMenuTitle(redo: false) == "Undo Rename 2 Sequences", "Bulk Rename is one library Undo step")
            selection = []
            try await focusCanvas()
            try await nativeKey(6, flags: .maskCommand, to: window)
            try await settle("⌘Z reached the Bulk Rename journal entry") { records.first { $0.id == donor.id }?.name == "pDonor" && !busy }
            let restoredNames = try await repository.records().reduce(into: [String: String]()) { $0[$1.id] = $1.name }
            try require(restoredNames[donor.id] == "pDonor" && restoredNames[origin.id] == "pOrigin-motif" && restoredNames[linear.id] == "lin-ends", "One ⌘Z restores both renamed sequences")
            try await requireIntact("after library operations")

            try require(try await repository.integrityCheck() == "ok", "SQLite integrity check")
            try await requireIntact("at the end")
            for key in ViewSetting.all { UserDefaults.standard.removeObject(forKey: key) }
            try Data(("PASS: Phase 3 acceptance · \(shots.count) screenshots in \(output.path)\n" + evidence.joined(separator: "\n") + "\n\nScreenshots:\n" + shots.joined(separator: "\n") + "\n").utf8).write(to: report)
        } catch {
            if let window = mainWindow { try? phase3Capture(window, to: output.appendingPathComponent(relaunch ? "relaunch-failure.png" : "failure.png")) }
            try? Data(("FAIL: \(error.localizedDescription)\n" + evidence.joined(separator: "\n") + "\n").utf8).write(to: report)
        }
        annotationEditor = nil; recordHistory = nil; bulkRename = nil; orfAnnotation = nil; orfListVisible = false
        libraryAnnotationTask?.cancel(); libraryAnnotation = nil
        for window in NSApp.windows where window.sheetParent == nil {
            if let sheet = window.attachedSheet { window.endSheet(sheet); sheet.orderOut(nil) }
        }
        try? await Task.sleep(for: .milliseconds(300))
        NSApp.terminate(nil)
    }

    /// The window with its sheets (nested too) and popovers drawn at their on-screen
    /// offsets, so placement and anchoring are visible in one image.
    fileprivate func phase3Capture(_ window: NSWindow, to url: URL) throws {
        func image(_ window: NSWindow) -> NSBitmapImageRep? {
            guard let view = window.contentView?.superview else { return nil }
            view.layoutSubtreeIfNeeded()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
            view.cacheDisplay(in: view.bounds, to: rep)
            return rep
        }
        func depth(_ child: NSWindow) -> Int? {
            var parent = child.sheetParent, level = 1
            while let current = parent { if current === window { return level }; parent = current.sheetParent; level += 1 }
            return child.className.contains("Popover") && child.isVisible ? 100 : nil
        }
        guard let base = image(window), let canvas = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: base.pixelsWide, pixelsHigh: base.pixelsHigh, bitsPerSample: 8,
                                                                      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { throw SeqDeckError.message("No capture") }
        canvas.size = window.frame.size // set before the context, which reads the point size once
        guard let context = NSGraphicsContext(bitmapImageRep: canvas) else { throw SeqDeckError.message("No capture context") }
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
        base.draw(in: NSRect(origin: .zero, size: window.frame.size))
        let overlays = NSApp.windows.filter { $0 !== window && $0.isVisible }.compactMap { child in depth(child).map { (child, $0) } }.sorted { $0.1 < $1.1 }
        for (child, _) in overlays {
            guard let rep = image(child) else { continue }
            rep.draw(in: NSRect(x: child.frame.minX - window.frame.minX, y: child.frame.minY - window.frame.minY, width: child.frame.width, height: child.frame.height))
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let png = canvas.representation(using: .png, properties: [:]) else { throw SeqDeckError.message("PNG encoding failed") }
        try png.write(to: url)
    }

    /// A SwiftUI button found in-process through its accessibility title and help text.
    fileprivate func phase3Button(in window: NSWindow, where matches: (_ title: String, _ help: String) -> Bool) -> NSAccessibilityProtocol? {
        func search(_ element: Any, depth: Int) -> NSAccessibilityProtocol? {
            guard depth < 60, let node = element as? NSAccessibilityProtocol else { return nil }
            let role: (() -> NSAccessibility.Role?)? = node.accessibilityRole, help: (() -> String?)? = node.accessibilityHelp
            let title: (() -> String?)? = node.accessibilityTitle, label: (() -> String?)? = node.accessibilityLabel
            let children: (() -> [Any]?)? = node.accessibilityChildren
            if role?() == .button, matches((title?() ?? nil) ?? (label?() ?? nil) ?? "", (help?() ?? nil) ?? "") { return node }
            for child in children?() ?? [] { if let found = search(child, depth: depth + 1) { return found } }
            return nil
        }
        return search(window, depth: 0)
    }
}

/// GenBank fixtures with seeded scaffolds. pP3-ORF (circular, 1,500 bp) has a 140 aa
/// ORF from base 1,351 across the origin to base 273 and a 99 aa reverse ORF annotated
/// as CDS repB; an unannotated T7 promoter (+) and lac operator (−) that pDonor annotates;
/// and the motif once on each strand. pOrigin-motif carries it across its origin and
/// lin-ends only across its (linear, so unjoined) ends.
private enum Phase3Fixture {
    static let motif = "GATTACAGGCCTTGAC"
    // T7 promoter and lac operator sequences as in GenBank X52328.1 (the lacO literal matches X52328.1's reverse strand).
    static let t7 = "TAATACGACTCACTATAGG", lacO = "AATTGTGAGCGGATAACAATT"
    private static let sense: [[UInt8]] = {
        let bases = Array("ACGT".utf8)
        return bases.flatMap { a in bases.flatMap { b in bases.map { c in [a, b, c] } } }.filter { Translation.aminoAcid($0) != "*" }
    }()
    private struct Generator {
        var state: UInt64
        mutating func next() -> Int { state = state &* 6364136223846793005 &+ 1442695040888963407; return Int(state >> 33) }
        mutating func filler(_ count: Int) -> [UInt8] { var bases = [UInt8](); for _ in 0..<count { bases.append(Array("ACGT".utf8)[next() % 4]) }; return bases }
        mutating func orf(_ residues: Int) -> [UInt8] {
            var bases = Array("ATG".utf8)
            for _ in 1..<residues { bases += Phase3Fixture.sense[next() % Phase3Fixture.sense.count] }
            return bases + Array("TAA".utf8)
        }
    }
    private static func put(_ text: [UInt8], at position: Int, in dna: inout [UInt8]) {
        for (offset, base) in text.enumerated() { dna[(position + offset) % dna.count] = base }
    }
    private static func reverse(_ text: String) -> [UInt8] { DNAAlphabet.reverseComplement(Array(text.utf8)) }
    private static func feature(_ key: String, _ location: String, _ qualifiers: [String]) -> String {
        "     " + key.padding(toLength: 16, withPad: " ", startingAt: 0) + location + "\n" + qualifiers.map { "                     /" + $0 + "\n" }.joined()
    }
    private static func genbank(_ name: String, _ dna: [UInt8], circular: Bool, _ features: [String]) -> String {
        "LOCUS       \(name) \(dna.count) bp DNA \(circular ? "circular" : "linear") SYN 01-JAN-2026\nDEFINITION  Synthetic Phase 3 acceptance fixture.\n"
            + "FEATURES             Location/Qualifiers\n" + features.joined() + "ORIGIN\n        1 " + String(decoding: dna, as: UTF8.self).lowercased() + "\n//\n"
    }
    static func files() -> [(String, String)] {
        var random = Generator(state: 1)
        var plasmid = random.filler(1500)
        let crossing = random.orf(140), repB = random.orf(99)
        put(Array("TAA".utf8), at: 1347, in: &plasmid); put(crossing, at: 1350, in: &plasmid)
        put(DNAAlphabet.reverseComplement(repB), at: 600, in: &plasmid); put(reverse("TAA"), at: 900, in: &plasmid)
        put(Array(t7.utf8), at: 480, in: &plasmid); put(reverse(lacO), at: 1240, in: &plasmid)
        put(Array(motif.utf8), at: 520, in: &plasmid); put(reverse(motif), at: 1280, in: &plasmid)
        let plasmidText = genbank("pP3-ORF", plasmid, circular: true, [
            feature("CDS", "complement(601..900)", ["label=\"repB\"", "codon_start=1", "transl_table=11", "product=\"replication protein B\""]),
            feature("misc_feature", "401..470", ["label=\"Resizable region\""]),
            feature("misc_feature", "931..950", ["label=\"Bulk A\""]),
            feature("misc_feature", "complement(join(1001..1040,1061..1100,1121..1160))", [
                "label=\"Split element\"", "note=\"Three reverse-strand parts, read 1160 to 1001\"", "note=\"A second note keeps its place\"",
                "ApEinfo_fwdcolor=\"#E58BC0\"", "ApEinfo_revcolor=\"#9A80D4\"", "pseudo"]),
            feature("misc_feature", "1171..1190", ["label=\"Bulk B\""]),
            feature("misc_feature", "1201..1230", ["label=\"Bulk C\""]),
            feature("rep_origin", "1300..1340", ["label=\"ori\""])
        ])
        var donorRandom = Generator(state: 2)
        var donor = donorRandom.filler(360)
        put(Array(t7.utf8), at: 50, in: &donor); put(Array(lacO.utf8), at: 150, in: &donor)
        let donorText = genbank("pDonor", donor, circular: true, [
            feature("promoter", "51..69", ["label=\"T7 promoter\""]),
            feature("protein_bind", "151..171", ["label=\"lac operator\""]),
            feature("misc_feature", "201..230", ["label=\"Donor tag\""])
        ])
        var originRandom = Generator(state: 3), endsRandom = Generator(state: 4)
        var origin = originRandom.filler(240), ends = endsRandom.filler(200)
        put(Array(motif.utf8), at: 232, in: &origin)
        put(Array(motif.utf8.dropFirst(8)), at: 0, in: &ends); put(Array(motif.utf8.prefix(8)), at: 192, in: &ends)
        return [("phase3-plasmid.gb", plasmidText), ("phase3-donor.gb", donorText),
                ("phase3-origin.gb", genbank("pOrigin-motif", origin, circular: true, [])), ("phase3-ends.gb", genbank("lin-ends", ends, circular: false, []))]
    }
}
#endif
