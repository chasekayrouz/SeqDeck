#if DEBUG
import AppKit
import SwiftUI
import SeqDeckCore

/// Import, export and comparison checks in a fresh isolated library (`--smoke-test`, redirected preferences):
/// screenshots of every exchange and comparison surface in Light and Dark at 1400×900 and
/// 1000×760, and functional checks through the model and `Repository`. Native Return/Escape
/// and menu arrow keys are CGEvents whose delivery is observed; buttons are pressed through
/// accessibility actions; drops use NSItemProvider. Native Open/Save panels are not driven:
/// their option views are shown in a DEBUG sheet host and destinations are supplied in-process.
extension AppModel {
    func runPhase4Acceptance() async {
        let args = CommandLine.arguments
        guard Self.isHarnessRun, let index = args.firstIndex(of: "--phase4-acceptance"), args.count > index + 1 else { return }
        let output = URL(fileURLWithPath: args[index + 1])
        let driver = Phase4Driver(output: output)
        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            guard let repository, let window = NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil }),
                  ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] != nil,
                  try await repository.records().isEmpty else { throw SeqDeckError.message("Requires a new isolated library, preferences home and mounted window") }
            driver.window = window
            try driver.require(libraryDirectory.path.contains("SeqDeckPhase4.") && libraryPreferences !== UserDefaults.standard,
                               "Isolated library \(libraryDirectory.path) with its own preference suite")
            // SwiftUI lazily vends its virtual accessibility nodes after a native client
            // requests them. This read does not change a system preference.
            let accessibilityClient = Process()
            accessibilityClient.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            accessibilityClient.arguments = ["-e", "tell application \"System Events\" to get entire contents of first window of (first application process whose unix id is \(ProcessInfo.processInfo.processIdentifier))"]
            accessibilityClient.standardOutput = FileHandle.nullDevice; accessibilityClient.standardError = FileHandle.nullDevice
            try accessibilityClient.run(); await Task.detached { accessibilityClient.waitUntilExit() }.value
            for key in ViewSetting.all { UserDefaults.standard.removeObject(forKey: key) }
            window.setContentSize(NSSize(width: 1400, height: 900)); window.makeKeyAndOrderFront(nil)
            let inputs = libraryDirectory.appendingPathComponent("Inputs")
            let exports = output.appendingPathComponent("Exports").appendingPathComponent(UUID().uuidString)
            driver.evidence.append("Exports: " + exports.path)
            try FileManager.default.createDirectory(at: inputs, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
            func file(_ name: String, _ bytes: Data) throws -> URL {
                let url = inputs.appendingPathComponent(name); try bytes.write(to: url); return url
            }
            func text(_ name: String, _ value: String) throws -> URL { try file(name, Data(value.utf8)) }
            func fasta(_ name: String, _ dna: String) -> String { ">\(name)\n\(dna)\n" }

            // MARK: Fixtures and the integrity baseline
            let dna = Phase4Fixture.dna
            let referenceURL = try text("reference.gb", Phase4Fixture.genbank(dna))
            let libraryURL = try text("library-read.fasta", fasta("Library read", dna))
            let trashURL = try text("trash.fasta", fasta("Trashed duplicate", "ACGTTGCACGATTCGA"))
            await importURLs([referenceURL, libraryURL, trashURL], destination: nil)
            let all = try await repository.records()
            guard let reference = all.first(where: { $0.name == "pP4-Exchange" }), let libraryRead = all.first(where: { $0.name == "Library read" }),
                  let trash = all.first(where: { $0.name == "Trashed duplicate" }) else { throw SeqDeckError.message(error ?? "Fixture import failed") }
            await changeTrash(ids: [trash.id], restore: false)
            let folder = try await repository.createFolder(name: "Captured destination", parentID: nil)
            let child = try await repository.createFolder(name: "Child", parentID: folder)
            await moveRecords(ids: [libraryRead.id], folderID: child)
            await refresh(); await open(reference.id)
            let original = try await repository.record(id: reference.id)
            /// DNA and original import bytes of every record, captured when it is first seen.
            var baseline = [String: (bases: String, source: Data)]()
            func requireIntact(_ step: String) async throws {
                for summary in try await repository.records() + repository.records(trash: true) where baseline[summary.id] == nil {
                    baseline[summary.id] = (try await repository.record(id: summary.id).bases, try await repository.originalSource(recordID: summary.id).bytes)
                }
                for (id, value) in baseline {
                    let record = try await repository.record(id: id)
                    guard record.bases == value.bases, try await repository.originalSource(recordID: id).bytes == value.source else {
                        throw SeqDeckError.message("DNA or original import changed \(step): \(record.summary.name)")
                    }
                }
                driver.evidence.append("DNA and original import bytes of \(baseline.count) records unchanged \(step)")
            }
            try await requireIntact("after fixture import")
            browserVisible = false; inspectorVisible = false; digestsVisible = false

            let sizes = [("standard", NSSize(width: 1400, height: 900)), ("narrow", NSSize(width: 1000, height: 760))]
            /// Every theme and size, with `prepare` re-run after each change (layout-dependent state).
            func shoot(_ name: String, prepare: (() async throws -> Void)? = nil) async throws {
                for (sizeName, size) in sizes {
                    window.setContentSize(size)
                    for theme in [AppAppearance.light, .dark] {
                        appearance = theme
                        // Inactive windows draw sheets without their default-button accent.
                        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
                        try await driver.pause(400)
                        try await prepare?()
                        try driver.capture(name + "-" + theme.rawValue + "-" + sizeName)
                        if let after = driver.afterCapture { driver.afterCapture = nil; try await after() }
                        var sheet = window.attachedSheet
                        while let shown = sheet {
                            try driver.require(window.frame.insetBy(dx: -1, dy: -1).contains(shown.frame), "\(name): sheet fits \(sizeName)", quiet: true)
                            sheet = shown.attachedSheet
                        }
                    }
                }
                window.setContentSize(sizes[0].1); appearance = .light
                try await driver.pause(200)
            }
            func closed() async throws { try await driver.until("Sheet dismissed", quiet: true) { window.attachedSheet == nil && !busy } }
            func sheet() async throws -> NSWindow {
                try await driver.until("Sheet mounted", quiet: true) { window.attachedSheet != nil }
                try await driver.pause(200); return window.attachedSheet!
            }
            func press(_ title: String, in target: NSWindow? = nil) throws {
                try driver.press(title, in: target ?? window.attachedSheet ?? window)
            }
            /// The option view of a native save panel, accepted with Return or cancelled with Escape.
            func savePanel(_ name: String, target: URL, cancel: Bool = false) async throws {
                let panel = try await sheet()
                try await shoot(name)
                try await driver.key(cancel ? 53 : 36, to: panel)
                try await closed()
                if !cancel { try await driver.until("Accepted options produced \(target.lastPathComponent)") { FileManager.default.fileExists(atPath: target.path) && !busy } }
            }
            func canvas() throws -> NucleotideView {
                guard let view = driver.views(NucleotideView.self, in: window).first(where: { !$0.isHiddenOrHasHiddenAncestor }) else { throw SeqDeckError.message("No sequence canvas") }
                return view
            }
            /// PDF, PNG and SVG of the shown view, each checked for its file signature; then Copy Image.
            func exportImages(_ stem: String, view expected: ImageExportView) async throws {
                try await driver.pause(400)
                let target = try imageExportTarget()
                try driver.require(target.view == expected, "\(stem): the mounted view exports as \(target.name)")
                for format in ImageExportFormat.allCases {
                    var options = ImageExportOptions(); options.format = format; options.extent = .whole
                    let url = exports.appendingPathComponent(stem + "." + format.fileExtension)
                    let plan = target.plan(options, selectionAvailable: true)
                    try driver.require(plan.problem == nil && !plan.pages.isEmpty, "\(stem) \(format.rawValue): \(plan.summary)", quiet: true)
                    runImageExport(target, options: options, plan: plan, to: url)
                    try await driver.until("\(stem) \(format.rawValue) completed", quiet: true) { imageExportTask == nil && !busy }
                    let data = try Data(contentsOf: url)
                    let valid = switch format {
                    case .pdf: data.starts(with: Data("%PDF".utf8)) && NSPDFImageRep(data: data) != nil
                    case .png: (NSBitmapImageRep(data: data)?.pixelsWide ?? 0) > 100
                    case .svg: String(decoding: data.prefix(400), as: UTF8.self).contains("<svg") && String(decoding: data.suffix(20), as: UTF8.self).contains("</svg>")
                    }
                    try driver.require(error == nil && data.count > 500 && valid, "\(stem).\(format.fileExtension) written: \(data.count.formatted()) bytes, valid \(format.rawValue)")
                }
                imageExportOptions.extent = .visible
                copyImage()
                try await driver.until("\(stem) Copy Image finished", quiet: true) { imageExportTask == nil && !busy }
                try driver.require(NSPasteboard.general.data(forType: .pdf)?.starts(with: Data("%PDF".utf8)) == true && NSBitmapImageRep(data: NSPasteboard.general.data(forType: .png) ?? Data()) != nil, "\(stem) Copy Image supplies valid PDF and PNG")
            }
            /// The Export Image options for the shown view, accepted into a PDF (or cancelled).
            func imageOptions(_ name: String, title: String, file: String, cancel: Bool = false) async throws {
                let target = try imageExportTarget()
                let state = ImageExportPanelState(target: target, options: imageExportOptions, selectionAvailable: true)
                let url = exports.appendingPathComponent(file)
                driver.showAccessory(title, content: ImageExportAccessory(state: state)) {
                    self.runImageExport(target, options: state.options, plan: target.plan(state.options, selectionAvailable: true), to: url)
                }
                try await savePanel(name, target: url, cancel: cancel)
                if cancel { try driver.require(!FileManager.default.fileExists(atPath: url.path), "Escape in the \(target.name) image options writes nothing") }
                else { try driver.require(try Data(contentsOf: url).starts(with: Data("%PDF".utf8)), "Accepted \(target.name) image options write \(file)") }
            }

            // MARK: Import review
            // Live, Trash and in-batch duplicates, a SnapGene file with import notes and a malformed file.
            let duplicateURL = try text("duplicates.fasta", fasta("Library duplicate", dna) + fasta("Trash duplicate", "ACGTTGCACGATTCGA") + fasta("New first", "AATTGGCCTTAACCGG") + fasta("New repeated", "AATTGGCCTTAACCGG"))
            let snapBytes = Phase4Fixture.snapGene()
            let snapURL = try file("Synthetic-SnapGene.dna", snapBytes)
            let malformedURL = try text("malformed.fasta", ">Invalid\nACGT!ACGT\n")
            func counts() async throws -> [Int] { [try await repository.records().count, try await repository.records(trash: true).count, try await repository.folders().count] }
            let beforeReview = try await counts()
            reviewImport([duplicateURL, snapURL, malformedURL], destination: folder)
            try await driver.until("Import review ready on screen") { importReview?.phase == .ready && window.attachedSheet != nil }
            guard let review = importReview else { throw SeqDeckError.message("No import review") }
            let rows = review.groups.flatMap(\.rows)
            try driver.require(review.groups.contains { $0.error != nil } && rows.flatMap(\.badges).contains { $0.text.hasPrefix("Already in Trash") }
                               && rows.flatMap(\.badges).contains { $0.text.hasPrefix("Already in library") } && rows.flatMap(\.badges).contains { $0.text.hasPrefix("Also in this import") },
                               "Review lists the malformed file and duplicates in the library, in Trash and within the batch")
            guard let snapRow = rows.first(where: { $0.format == "SnapGene" }) else { throw SeqDeckError.message("No SnapGene row") }
            try driver.require(snapRow.warnings.count == 2 && snapRow.warnings.contains { $0.contains("primers, notes") } && snapRow.warnings.contains { $0.contains("Dam methylation") },
                               "SnapGene import notes (methylation; primers and notes kept in the original) are listed before import")
            review.expanded = [snapRow.id]
            try await shoot("01-Import-Review")
            let duringReview = try await counts()
            try driver.require(duringReview == beforeReview && review.preview != nil, "The import preview stores nothing while it awaits confirmation")
            try press("Skip Duplicates (3)")
            try driver.require(review.included.count == 2, "Skip Duplicates unchecks the library, Trash and repeated in-batch matches")
            try driver.require(delegateTerminationReply() == .terminateCancel, "Quit is refused while an import awaits confirmation")
            try await shoot("02-Import-Review-Skipped")
            try await driver.key(36, to: try await sheet()); try await closed()
            let imported = try await repository.records(folderID: folder)
            let skippedNames = try await repository.records().filter { ["Library duplicate", "Trash duplicate", "New repeated"].contains($0.name) }
            try driver.require(Set(imported.map(\.name)) == ["New first", "Synthetic-SnapGene"] && skippedNames.isEmpty,
                               "Native Return imports only the two checked sequences, into the captured folder")
            guard let snapRecord = imported.first(where: { $0.name == "Synthetic-SnapGene" }) else { throw SeqDeckError.message("No SnapGene record") }
            let snapSource = try await repository.originalSource(recordID: snapRecord.id).bytes, snapTopology = try await repository.record(id: snapRecord.id).topology
            try driver.require(snapSource == snapBytes && snapTopology == .circular,
                               "The SnapGene original is stored byte for byte; its topology is circular")
            try await requireIntact("after the reviewed import")
            await open(reference.id)

            // Finder entry point queues behind an actual annotation sheet; each arrival retains its destination.
            let first = try text("queued-folder.fasta", fasta("Queued folder", "AAGGCCATTCGAGCTA"))
            let second = try text("queued-root.fasta", fasta("Queued root", "TTGGCCATTCGAGCTA"))
            location = folder; await refresh(); selectedFeatureID = original.features[0].id; editAnnotation(create: false)
            let annotationSheet = try await sheet()
            openExternal([first]); location = "favorites"; openExternal([second])
            try driver.require(pendingImports.count == 2 && importReviewPending == nil, "Finder opens queue behind a mounted annotation sheet")
            try await driver.key(53, to: annotationSheet)
            try await driver.until("Annotation sheet cancelled") { annotationEditor == nil }
            // A clean queued preview may finish during sheet dismissal, in which case it
            // correctly waits as a review rather than committing behind that sheet.
            for ordinal in 0..<2 {
                try await driver.until("Queued batch drains or becomes reviewable", quiet: true) {
                    importReview?.phase == .ready || (pendingImports.isEmpty && importReviewPending == nil && !busy)
                }
                if let queuedReview = importReview {
                    try driver.require(queuedReview.destination == (ordinal == 0 ? folder : nil), "A queued review keeps its arrival destination")
                    try await driver.key(36, to: try await sheet())
                    try await driver.until("Queued batch committed", quiet: true) { importReviewPending !== queuedReview }
                }
            }
            try await driver.until("Queued Finder imports finish", quiet: true) { pendingImports.isEmpty && importReviewPending == nil && !busy }
            try await closed()
            let queued = try await repository.records()
            try driver.require(queued.first { $0.name == "Queued folder" }?.folderID == folder && queued.first { $0.name == "Queued root" }?.folderID == nil, "Queued Finder batches keep their folder and root destinations across navigation")
            let favoriteDrop = try text("favorite-drop.fasta", fasta("Favorites file drop", "CCGGAATTGCAACGTA"))
            let trashDrop = try text("trash-drop.fasta", fasta("Trash file drop", "GGCCAATTGCAACGTA"))
            try driver.require(handleFavoriteDrop([NSItemProvider(contentsOf: favoriteDrop)!]), "Favorites accepts a file provider")
            try await driver.until("Favorites drop imported", quiet: true) { importReviewPending == nil && !busy && pendingImports.isEmpty && active?.summary.name == "Favorites file drop" }
            try driver.require(handleDrop([NSItemProvider(contentsOf: trashDrop)!], on: .trash), "Trash accepts a file provider")
            try await driver.until("Trash drop imported", quiet: true) { importReviewPending == nil && !busy && active?.summary.name == "Trash file drop" }
            let drops = try await repository.records().filter { $0.name.hasSuffix("file drop") }
            try driver.require(drops.count == 2 && drops.allSatisfy { $0.folderID == nil && $0.deletedAt == nil }, "Files dropped on Favorites or Trash import as live root records")
            location = "all"; await refresh(); await open(reference.id)
            let beforeCancelledImport = try await repository.records().count
            let slowImport = try text("cancel-reading.fasta", fasta("Cancelled import", String(repeating: "ACGT", count: 500_000)))
            reviewImport([slowImport], destination: nil)
            guard let reading = importReviewPending else { throw SeqDeckError.message("No cancellable import read") }
            try driver.require(delegateTerminationReply() == .terminateCancel, "Quit is refused while an import is being read")
            await Task.yield()
            endImportReview(reading)
            try await driver.pause(300)
            let afterCancelledImport = try await repository.records().count
            try driver.require(importReviewPending == nil && importReview == nil && afterCancelledImport == beforeCancelledImport, "A cancelled import read stores nothing and publishes no late review")
            try await requireIntact("after queued, dropped and cancelled imports")

            // MARK: Copy As
            activeViewMode = .sequence
            selectedBases = 45..<210
            let region = sequenceSelection!.region!
            try await driver.pause(400)
            /// The canvas's own context menu for the selection, popped up and walked with native arrow keys.
            func contextMenu() async throws -> (menu: NSMenu, point: NSPoint, view: NucleotideView) {
                let nucleotides = try canvas()
                guard let base = nucleotides.basePoint(60) else { throw SeqDeckError.message("No base geometry") }
                nucleotides.scrollToVisible(CGRect(x: base.x, y: base.y - 80, width: 1, height: 160))
                try await driver.pause(200)
                guard let point = nucleotides.basePoint(60),
                      let event = NSEvent.mouseEvent(with: .rightMouseDown, location: nucleotides.convert(point, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
                      let menu = nucleotides.menu(for: event) else { throw SeqDeckError.message("No canvas context menu") }
                return (menu, point, nucleotides)
            }
            for (sizeName, size) in sizes {
                window.setContentSize(size)
                for theme in [AppAppearance.light, .dark] {
                    appearance = theme; try await driver.pause(400)
                    if let selected = sequenceSelection { chooseSequence(selected, reveal: true) }
                    try await driver.pause(300)
                    var drawn = 0
                    for _ in 0..<3 {
                        let shown = try await contextMenu()
                        guard let index = shown.menu.items.firstIndex(where: { $0.title == "Copy As" }) else { throw SeqDeckError.message("Canvas context menu has no Copy As") }
                        drawn = try await driver.popUp(shown.menu, at: shown.point, in: shown.view, keys: Array(repeating: 125, count: index + 1) + [124],
                                                       name: "03-Copy-As-Submenu-\(theme.rawValue)-\(sizeName)")
                        if drawn >= 2 { break }
                    }
                    try driver.require(drawn >= 2, "Copy As submenu captured open beside the canvas context menu (\(drawn) menu windows, \(theme.rawValue) \(sizeName))", quiet: sizeName != "standard" || theme != .light)
                }
            }
            window.setContentSize(sizes[0].1); appearance = .light
            try await driver.pause(300)
            guard let copyAs = try await contextMenu().menu.items.first(where: { $0.title == "Copy As" })?.submenu else { throw SeqDeckError.message("No Copy As submenu") }
            try driver.require(copyAs.items.map(\.title) == ["FASTA", "FASTA, Reverse Complement", "Location", "Protein, Top Strand (Frame +1)", "Protein FASTA", "Rich Text"] && copyAs.items.allSatisfy(\.isEnabled),
                               "Copy As lists \(copyAs.items.map(\.title).joined(separator: ", ")), all enabled for a 165 bp selection")
            NSPasteboard.general.clearContents()
            copyAs.performActionForItem(at: 0)
            try await driver.until("Copy As ▸ FASTA from the context menu", quiet: true) { NSPasteboard.general.string(forType: .string)?.hasPrefix(">") == true }
            try driver.require(NSPasteboard.general.string(forType: .string) == String(decoding: try RegionExport.fasta(active!, region: region, reverseComplement: false), as: UTF8.self),
                               "Context menu Copy As ▸ FASTA copies the selected bases")
            for (label, format) in [("Reverse FASTA", SelectionCopyFormat.fasta(reverseComplement: true)), ("Location", .location), ("Protein", .protein), ("Protein FASTA", .proteinFASTA)] {
                copySelection(as: format)
                let copied = NSPasteboard.general.string(forType: .string) ?? ""
                switch format {
                case .fasta(let reverse): try driver.require(copied == String(decoding: try RegionExport.fasta(active!, region: region, reverseComplement: reverse), as: UTF8.self), "Copy As \(label) matches the selected bases")
                case .location: try driver.require(copied == "46..210", "Copy As Location is one-based inclusive: 46..210")
                case .protein: try driver.require(copied == RegionExport.protein(active!, region: region, frame: 0, reverse: false), "Copy As Protein translates the selected DNA")
                case .proteinFASTA: try driver.require(copied.hasPrefix(">") && copied.contains("\n"), "Copy As Protein FASTA writes a header and protein")
                case .richText: break
                }
            }
            copySelection(as: .richText)
            try await driver.until("Copy As Rich Text publishes RTF and plain text") { NSPasteboard.general.data(forType: .rtf) != nil && message.hasPrefix("Copied") }
            try driver.require(NSPasteboard.general.string(forType: .string)?.contains(String(dna.dropFirst(45).prefix(20))) == true, "Rich text contains the selected bases")

            // MARK: Export Selection
            let clipped = try RegionExport.clip(active!, region: region)
            try driver.require(clipped.excluded.map(\.label) == ["Coordinate qualifier"] && clipped.record.features.contains { $0.rawLocation.contains("<") || $0.rawLocation.contains(">") },
                               "The clipped region keeps partial features and excludes the one with /rpt_unit_range coordinates")
            let regionFile = exports.appendingPathComponent("selection.gb")
            let selectionOptions = SelectionExportOptions(record: active!, region: region, clipped: .success(clipped))
            driver.showAccessory("Export Selection", content: SelectionExportAccessory(options: selectionOptions)) {
                Task { await self.exportSelection(selectionOptions, to: regionFile) }
            }
            try await savePanel("04-Export-Selection-Excluded", target: regionFile)
            let selectedBytes = try Data(contentsOf: regionFile)
            // Round trip through the library's own importer, into a folder of its own.
            let roundTripFolder = try await repository.createFolder(name: "Round trip", parentID: nil)
            let roundTripIDs = try await repository.importSequences(urls: [regionFile], folderID: roundTripFolder)
            let reread = try await repository.record(id: roundTripIDs[0])
            let sameFeatures = reread.features.map(\.rawLocation) == clipped.record.features.map(\.rawLocation)
                && reread.features.map { $0.qualifiers.map(\.key) } == clipped.record.features.map { $0.qualifiers.map(\.key) }
            try driver.require(selectedBytes == (try clipped.genbank()) && roundTripIDs.count == 1 && reread.bases == String(dna.dropFirst(45).prefix(165)) && reread.topology == .linear && sameFeatures,
                               "Clipped GenBank round-trips through import: \(reread.features.map(\.rawLocation).joined(separator: ", ")) on a linear 165 bp record")
            await refresh()
            driver.showAccessory("Export Selection", content: SelectionExportAccessory(options: selectionOptions)) {
                Task { await self.exportSelection(selectionOptions, to: exports.appendingPathComponent("cancelled-selection.gb")) }
            }
            try await driver.key(53, to: try await sheet()); try await closed()
            try driver.require(!FileManager.default.fileExists(atPath: exports.appendingPathComponent("cancelled-selection.gb").path), "Native Escape cancels the selection export without output")
            try await requireIntact("after copy and selection export")

            // MARK: Export Image: sequence and maps
            selectedBases = nil
            for (number, mode, view) in [("05", SequenceViewMode.sequence, ImageExportView.sequence), ("06", .linear, .map), ("07", .plasmid, .map)] {
                activeViewMode = mode; try await driver.pause(500)
                let stem = mode.rawValue.replacingOccurrences(of: " ", with: "-")
                try await exportImages(stem, view: view)
                try await imageOptions("\(number)-Image-Options-\(stem)", title: "Export \(mode.rawValue) Image", file: "accepted-\(stem).pdf")
            }
            activeViewMode = .sequence

            // MARK: Comparison inputs
            showComparison()
            let session = comparisons[reference.id]!
            session.intent = .whole
            let readURL = try text("sequencing-read.fasta", fasta("File read · missense", Phase4Fixture.query))
            session.add(urls: [readURL])
            try await driver.until("File query aligned with protein consequences") { !session.running && session.results.count == 1 && session.selectedTranslation != nil }
            try driver.require(session.selectedTranslation!.consequences.contains { $0.kind == .missense }, "A file query shows its DNA-derived missense consequence")
            try await shoot("08-Pairwise-Protein-Effects")
            // Actual workspace buttons with in-process accessibility actions.
            session.removeAll(); try await driver.pause()
            try press("Paste Sequence…", in: window)
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(fasta("Pasted read", Phase4Fixture.query), forType: .string)
            try await driver.pause(200)
            try press("Paste from Clipboard")
            try await shoot("09-Comparison-Paste")
            try press("Add"); try await closed()
            try await driver.until("Pasted query aligned") { !session.running && session.results.count == 1 }
            session.removeAll(); try await driver.pause()
            try press("Add from Library…", in: window)
            try await driver.pause(300)
            try await shoot("10-Comparison-Library-Picker")
            try await driver.key(53, to: try await sheet()); try await closed()
            session.add(recordIDs: [libraryRead.id])
            try await driver.until("Library snapshot aligned") { !session.running && session.results.count == 1 }
            try driver.require(session.results.first?.query.bases == dna, "A library query uses the record's current DNA")
            try driver.require(session.handleDrop([NSItemProvider(object: fasta("Dropped read · missense", Phase4Fixture.query) as NSString)]), "Comparison accepts a text drop provider")
            try await driver.until("Dropped query aligned") { !session.running && session.results.count == 2 }
            session.add(inputs: [ComparisonInput(id: "indel-read", name: "Indel read", bases: Phase4Fixture.indel)])
            try await driver.until("Indel query aligned") { !session.running && session.results.count == 3 }
            session.select(session.results[1].id)
            session.selection = 30..<150
            try await shoot("11-Pairwise-Selected")
            try await exportImages("Pairwise", view: .comparison)
            try await imageOptions("12-Image-Options-Pairwise", title: "Export Comparison Image", file: "accepted-pairwise.pdf")

            // MARK: Multiple alignment
            session.mode = .multiple
            try await driver.until("Multiple alignment mounted") { !session.running && session.alignment != nil && session.showsMultipleAlignment }
            guard let alignment = session.alignment else { throw SeqDeckError.message("No multiple alignment") }
            try driver.require(alignment.rows.count == 4 && alignment.columns.count == dna.count + 3 && alignment.columns.filter(\.isInsertion).count == 3,
                               "Three placed queries on \(alignment.columns.count) columns, with the indel read's 3 inserted columns")
            // Column selection across the insertion maps to reference bases only.
            guard let from = alignment.columns.firstIndex(where: { $0.referencePosition == 440 }), let to = alignment.columns.firstIndex(where: { $0.referencePosition == 459 }),
                  let after = alignment.columns.firstIndex(where: { $0.referencePosition == 600 }) else { throw SeqDeckError.message("No reference columns") }
            session.selectAlignmentColumns(from..<(to + 1), row: 3, reveal: false)
            try driver.require(to + 1 - from == 23 && after == 603 && sequenceSelection?.region == SequenceRegion(start: 440, count: 20, length: dna.count, circular: false) && comparisonVisible,
                               "MSA columns \(from + 1)–\(to + 1) (with 3 inserted) select reference 441–460; column 604 is reference 601")
            session.selectAlignmentColumns(55..<90, row: 2, reveal: false)
            try driver.require(sequenceSelection?.region == SequenceRegion(start: 55, count: 35, length: dna.count, circular: false), "MSA columns 56–90 select reference 56–90 before the insertion")
            try await shoot("13-Multiple-Consensus-Protein") { session.msaTarget = 55..<90; session.navigationToken += 1; try await driver.pause(250) }
            try await exportImages("Multiple", view: .comparison)
            try await imageOptions("14-Image-Options-Multiple", title: "Export Multiple Alignment Image", file: "cancelled-multiple.pdf", cancel: true)

            // Actual annotation sheet Save, Undo/Redo and History restore keep the analyses.
            let analysisIDs = session.results.map(\.analysisID)
            let baselineVersion = try await repository.versionSummaries(recordID: reference.id).last!
            comparisonVisible = false
            selectedFeatureID = original.features.first { $0.type == "CDS" }!.id
            editAnnotation(create: false)
            let editorSheet = try await sheet()
            try await driver.type("Reviewed CDS", in: editorSheet)
            try await driver.key(36, to: editorSheet); try await closed()
            comparisonVisible = true
            try await driver.until("Annotation Save refreshes the retained protein rows") { session.selectedTranslation?.cds.contains { $0.label == "Reviewed CDS" } == true }
            try driver.require(session.results.map(\.analysisID) == analysisIDs && comparisons[reference.id] === session && session.alignment != nil,
                               "An annotation edit keeps the immutable pairwise analyses and the multiple alignment")
            await undoAnnotation()
            try await driver.until("Undo refreshes the protein label") { session.selectedTranslation?.cds.contains { $0.label == "Phase4 CDS" } == true }
            await undoAnnotation(redo: true)
            try await driver.until("Redo refreshes the protein label") { session.selectedTranslation?.cds.contains { $0.label == "Reviewed CDS" } == true }
            _ = try await restoreVersion(recordID: reference.id, source: baselineVersion, expectedCurrentVersionID: active!.versionID)
            try await driver.until("History restore rebinds the retained protein rows") { session.selectedTranslation?.cds.contains { $0.label == "Phase4 CDS" } == true }
            try driver.require(session.results.map(\.analysisID) == analysisIDs && comparisonVisible && session.showsMultipleAlignment, "History restore keeps the comparison, its identity and the Multiple view")
            try await shoot("15-Multiple-After-Annotation-Edit")
            // Show in Sequence: the selected columns become the reference selection.
            session.selectAlignmentColumns(55..<90, row: nil, reveal: true)
            try driver.require(!comparisonVisible && sequenceSelection?.region?.start == 55 && sequenceSelection?.region?.count == 35, "Show in Sequence leaves the comparison with reference 56–90 selected")
            comparisonVisible = true; try await driver.pause(300)
            session.mode = .pairwise; try await driver.pause(400)
            try await exportImages("Pairwise-After-Edit", view: .comparison)
            // Cancel and quit: nothing published after cancellation; busy until acknowledged.
            var cancelOptions = ImageExportOptions(); cancelOptions.extent = .whole
            let cancelTarget = try imageExportTarget(), cancelledImage = exports.appendingPathComponent("cancelled-active.pdf")
            runImageExport(cancelTarget, options: cancelOptions, plan: cancelTarget.plan(cancelOptions, selectionAvailable: true), to: cancelledImage)
            try driver.require(busy && delegateTerminationReply() == .terminateCancel, "Quit is refused during an image export")
            cancelImageExport()
            try await driver.until("Image cancellation acknowledged") { imageExportTask == nil && !busy }
            try driver.require(!FileManager.default.fileExists(atPath: cancelledImage.path), "A cancelled image export publishes no file")
            session.compare(inputs: (0..<10).map { ComparisonInput(id: "cancel-\($0)", name: "Cancel \($0)", bases: dna) })
            session.cancel(); let completed = session.results.count
            try await driver.pause(300)
            try driver.require(!session.running && session.results.count == completed, "A cancelled comparison rejects late results")
            comparisonVisible = false
            try await requireIntact("after comparisons and annotation edits")

            // MARK: Virtual gel
            try await driver.until("Restriction sites ready") { !activeRestrictionResults.isEmpty }
            digestResult = gelDigest(["EcoRI"]); digestWorkspace = true; gelVisible = true
            gelSession = GelSession(lanes: [GelLaneSpec(enzymes: ["EcoRI"]), GelLaneSpec(enzymes: ["BamHI", "EcoRI"]), GelLaneSpec(enzymes: [])])
            gelLadderIDs = ["N3200", "SM1331", "N3231"]
            try await driver.pause(500)
            guard let figure = virtualGelFigure() else { throw SeqDeckError.message("No gel figure") }
            try driver.require(figure.lanes.count == 5 && figure.sampleCount == 3 && figure.lanes.first?.ladder?.id == "N3200" && figure.lanes.last?.ladder?.id == "SM1331" && figure.hasUncutCircle,
                               "The gel shows 3 sample lanes between 2 ladders (a third ladder is not drawn), including uncut circular DNA")
            addGelLane(["HindIII"])
            editGelLanes { $0.append(GelLaneSpec(enzymes: ["PstI"])) }
            try driver.require(gelSession.lanes.count == VirtualGel.maximumSampleLanes, "Adding a fourth sample lane is refused; edits keep at most 3")
            let samples = gelSession.lanes.compactMap { lane in gelDigest(lane.enzymes).map { GelSample(recordID: reference.id, digest: $0, label: lane.label) } }
            let ladder = LadderCatalog.ladders[0]
            let fourSamples = (try? VirtualGel(lanes: (samples + [samples[0]]).map { .sample($0) })) == nil
            let threeLadders = (try? VirtualGel(lanes: [.ladder(ladder), .sample(samples[0]), .ladder(ladder), .ladder(ladder)])) == nil
            try driver.require(fourSamples && threeLadders && (try? VirtualGel(lanes: [.ladder(ladder)] + samples.map { .sample($0) } + [.ladder(ladder)])) != nil,
                               "VirtualGel rejects 4 sample lanes and 3 ladders; 3 samples with 2 ladders are accepted")
            try driver.require(driver.hasText("Supercoiled", in: window), "The gel states the uncut-circle mobility caveat")
            try await shoot("16-Gel-Three-Samples-Two-Ladders")
            // Band hover from a native mouse-moved event, and the pinned (clicked) band list.
            guard let sampleIndex = figure.lanes.firstIndex(where: { $0.sample?.digest.fragments.count == 2 }) else { throw SeqDeckError.message("No two-fragment lane") }
            let band = figure.lanes[sampleIndex].lane.bands[0]
            try await shoot("17-Gel-Band-Hover") {
                guard let shown = ImageExportRegistry.gel, let frame = driver.accessibilityFrame("Virtual gel", in: window) else { throw SeqDeckError.message("Gel is not on screen") }
                let layout = GelLayout(size: shown.size, figure: figure), rect = layout.bandRect(lane: sampleIndex, band: band)
                try driver.require(layout.hit(CGPoint(x: rect.midX, y: rect.midY), figure: figure) != nil, "The band's centre hit-tests to its lane and band", quiet: true)
                try driver.require(abs(frame.width - shown.size.width) < 2 && abs(frame.height - shown.size.height) < 2,
                                   "The gel's frame \(frame) matches its drawn size \(shown.size), also while a band readout shows", quiet: true)
                driver.hover(NSPoint(x: frame.minX + rect.midX, y: frame.maxY - rect.midY))
                try await driver.pause(350)
            }
            // The gel hides its children from accessibility, so the readout is checked in the screenshots.
            driver.evidence.append("The pointer rests on the 700 bp BamHI + EcoRI band for 17-Gel-Band-Hover (readout checked in the captures)")
            driver.restorePointer()
            gelSession.pinned = GelPin(lane: figure.lanes[sampleIndex].id, bands: [0])
            try await shoot("18-Gel-Pinned-Band-List")
            try await exportImages("Gel", view: .gel)
            try await imageOptions("19-Image-Options-Gel", title: "Export Gel Image", file: "accepted-gel.pdf")
            if case .sample(_, let digest) = figure.lanes[sampleIndex].content {
                selectFragment(digest.fragments[0])
                try driver.require(sequenceSelection != nil, "Choosing a listed fragment selects its source DNA")
            }
            digestWorkspace = false; gelVisible = false; gelSession.pinned = nil
            try await requireIntact("after the virtual gel")

            // MARK: Export Folder and Export Library
            browserVisible = true
            promptLibraryExport(folderID: folder)
            guard let folderExport = libraryExport else { throw SeqDeckError.message("No folder export session") }
            folderExport.fasta = true
            try await shoot("20-Export-Folder-Options")
            try await driver.key(53, to: try await sheet()); try await closed()
            promptLibraryExport(folderID: nil)
            guard let export = libraryExport else { throw SeqDeckError.message("No library export session") }
            export.fasta = true; export.includeTrash = true
            try await shoot("21-Export-Library-Options")
            let libraryDestination = exports.appendingPathComponent("Library")
            try FileManager.default.createDirectory(at: libraryDestination, withIntermediateDirectories: true)
            runLibraryExport(export, to: libraryDestination)
            try await driver.until("Library export finished") { !busy && !export.running }
            guard case .finished(let result) = export.phase else { throw SeqDeckError.message("Library export did not finish: \(export.phase)") }
            let totalExported = try await repository.records().count + repository.records(trash: true).count
            try driver.require(result.manifest.records.count == totalExported && result.problems.isEmpty, "Export Library writes all \(totalExported) live and Trash records in the chosen formats")
            try press("Verify Export")
            try await driver.until("Export checksums verified") { if case .passed = export.verification { return true }; return false }
            try driver.require(try LibraryExport.verify(libraryDestination).isEmpty, "The manifest verifies independently of the sheet")
            try await shoot("22-Export-Library-Verified")
            try await driver.key(36, to: try await sheet()); try await closed()
            // Progress: a real export of 2,000 records, captured while it runs, then cancelled.
            let bulkFolder = try await repository.createFolder(name: "Bulk export", parentID: nil)
            let bulk = (0..<2000).map { ">Bulk \($0)\n" + String(repeating: "ACGTTGCA", count: 40 + $0 % 9) + "\n" }.joined()
            _ = try await repository.importSequences(urls: [try text("bulk.fasta", bulk)], folderID: bulkFolder)
            await refresh()
            promptLibraryExport(folderID: bulkFolder)
            guard let bulkExport = libraryExport else { throw SeqDeckError.message("No bulk export session") }
            bulkExport.fasta = true
            var attempt = 0
            try await shoot("23-Export-Folder-Progress") {
                attempt += 1
                let destination = exports.appendingPathComponent("Cancelled-\(attempt)")
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
                self.runLibraryExport(bulkExport, to: destination)
                try driver.require(self.busy && bulkExport.running && self.delegateTerminationReply() == .terminateCancel, "Quit is refused during a folder export", quiet: attempt > 1)
                try await driver.until("Export progress shown", quiet: true) { (bulkExport.progress?.done ?? 0) > 0 || !bulkExport.running }
                guard bulkExport.running, let progress = bulkExport.progress, progress.done < progress.total else { throw SeqDeckError.message("The bulk export finished before its progress could be captured") }
                try await driver.pause(150)
                driver.afterCapture = {
                    bulkExport.task?.cancel()
                    try await driver.until("Cancellation acknowledged", quiet: true) { !self.busy && !bulkExport.running }
                    guard case .stopped = bulkExport.phase else { throw SeqDeckError.message("A cancelled export completed") }
                    try driver.require(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty, "Cancel removes every file and manifest written (run \(attempt))")
                }
            }
            try await shoot("24-Export-Folder-Cancelled")
            try await driver.key(53, to: try await sheet()); try await closed()
            browserVisible = false
            try await requireIntact("after library exports")

            // MARK: Backups
            browserVisible = true; await refresh()
            try driver.require(lastBackup == nil && backupIsStale && backupStatusText == "Last backup: Never", "A new library reports no backup (stale badge)")
            try await shoot("25-Backup-Status-None")
            /// The sidebar footer's backup menu, opened through its AppKit control.
            func backupMenu(_ name: String) async throws {
                let footer = driver.views(NSView.self, in: window).filter { view in
                    let frame = view.convert(view.bounds, to: nil)
                    return frame.minY < 60 && frame.minX < 300 && frame.width < 60 && frame.width > 8
                }
                guard let control = footer.first(where: { ($0 as? NSControl)?.accessibilityLabel() == backupStatusText || $0.accessibilityLabel() == backupStatusText }) as? NSControl
                        ?? footer.compactMap({ $0 as? NSPopUpButton }).last else {
                    driver.evidence.append("NOTE: backup menu control not found in-process: " + Set(footer.map { $0.className }).sorted().joined(separator: ", "))
                    return
                }
                for (sizeName, size) in sizes {
                    window.setContentSize(size)
                    for theme in [AppAppearance.light, .dark] {
                        appearance = theme; try await driver.pause(400)
                        let drawn = try await driver.trackMenu(keys: [], name: "\(name)-\(theme.rawValue)-\(sizeName)") { control.performClick(nil) }
                        if drawn == 0 { driver.evidence.append("NOTE: \(control.className) opened no menu for \(name)") }
                        else if sizeName == "standard" && theme == .light { driver.evidence.append("\(name): the backup status menu is open (\(control.className))") }
                    }
                }
                window.setContentSize(sizes[0].1); appearance = .light
                try await driver.pause(300)
            }
            try await backupMenu("25b-Backup-Menu-Never")
            let backup = try await repository.backup()
            refreshBackupStatus()
            try await driver.until("Backup status refreshes") { lastBackup != nil && !backupIsStale }
            func resolved(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }
            try driver.require(resolved(backup.deletingLastPathComponent()) == resolved(libraryDirectory.appendingPathComponent("Backups"))
                               && resolved(backupDirectory) == resolved(backup.deletingLastPathComponent()) && backupStatusText.contains("just now"),
                               "Backups go to the isolated library's Backups folder; status: \(backupStatusText)")
            try driver.require(!repository.needsBackup() && Self.isHarnessRun && delegateTerminationReply() == .terminateNow,
                               "A recent backup satisfies the quit age gate; harness runs never back up on quit")
            try await backupMenu("26b-Backup-Menu-Recent")
            try await driver.openSettings(tab: 0, label: "General")
            let quitToggle = driver.settingsWindow.map { settings in driver.views(NSButton.self, in: settings).contains { $0.title.hasPrefix("Back up when quitting") } || driver.hasText("Back up when quitting", in: settings) } ?? false
            try driver.require(quitToggle, "Settings ▸ General shows the quit-backup preference and backup status")
            try await shoot("26-Settings-Backup-Status") { driver.placeSettings(); try await driver.pause(150) }
            driver.closeSettings()
            let beforeBackup = try Data(contentsOf: backup)
            verifyLatestBackup()
            try driver.require(backupVerification.map { resolved($0.url) } == resolved(backup), "Verify Latest Backup opens the newest backup")
            try await driver.until("Backup verification result mounted") { driver.hasText("Backup verified", in: window.attachedSheet) }
            try await shoot("27-Backup-Verified")
            try await driver.key(36, to: try await sheet()); try await closed()
            try driver.require(try Data(contentsOf: backup) == beforeBackup && !FileManager.default.fileExists(atPath: backup.path + "-wal") && !FileManager.default.fileExists(atPath: backup.path + "-journal"),
                               "Verification leaves the backup's bytes unchanged and creates no journal")
            backupVerification = BackupVerificationRequest(url: databaseURL)
            try await driver.until("Live repository refusal mounted") { driver.hasText("SeqDeck could not read this file", in: window.attachedSheet) }
            try await shoot("28-Backup-Live-Refused")
            try await driver.key(36, to: try await sheet()); try await closed()

            // MARK: Final checks
            try await requireIntact("at the end")
            try driver.require(try await repository.originalSource(recordID: reference.id).bytes == Data(Phase4Fixture.genbank(dna).utf8), "The reference's original GenBank bytes are the fixture file")
            try driver.require(try await repository.integrityCheck() == "ok", "SQLite integrity check")
            for key in ViewSetting.all { UserDefaults.standard.removeObject(forKey: key) }
            driver.evidence.append("Coverage limits: native Open/Save panels are not driven (their option views are shown in a DEBUG sheet host and destinations are supplied in-process). Buttons are pressed through accessibility actions and drops are NSItemProvider calls, not OS pointer drags. Band hover is a synthetic mouse-moved event. Quit checks call the application delegate's reply, which under --smoke-test refuses only running work and shows no alert. Quit backup is bypassed by --smoke-test; scripts/phase4-acceptance.sh exercises it with a native ⌘Q in a second isolated library.")
            try driver.finish("PASS: Phase 4 acceptance · \(driver.shots.count) screenshots in \(output.path)")
        } catch {
            driver.restorePointer()
            try? driver.capture("failure")
            try? driver.finish("FAIL: \(error.localizedDescription)")
        }
        // Failed runs must not strand a model operation and make terminateCancel hide their report.
        resetExchangeState(); annotationEditor = nil; busy = false
        for window in NSApp.windows where window.sheetParent == nil {
            if let sheet = window.attachedSheet { window.endSheet(sheet); sheet.orderOut(nil) }
        }
        try? await driver.pause(500)
        NSApp.terminate(nil)
    }

    /// The reply `AppDelegate.applicationShouldTerminate` gives AppKit. `.terminateNow` marks the
    /// library as terminating for the exit that follows; this check does not exit, so it clears the mark.
    private func delegateTerminationReply() -> NSApplication.TerminateReply? {
        guard library.openTask == nil, let windows = library.windows else { return nil }
        let reply = windows.terminationReply()
        if reply == .terminateNow { library.terminating = false }
        return reply
    }

    /// A separate, explicitly addressed synthetic library exercises the real termination
    /// delegate, without --smoke-test's quit-backup bypass. The script checks the closed file.
    func runPhase4QuitAcceptance() async {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--phase4-quit-acceptance"), args.count > index + 1 else { return }
        let output = URL(fileURLWithPath: args[index + 1])
        let driver = Phase4Driver(output: output)
        // Outside its isolated library this changes nothing, not even the backup-on-quit preference, and doesn't quit.
        guard !Self.isHarnessRun,
              ProcessInfo.processInfo.environment["SEQDECK_DATABASE_PATH"] == databaseURL.path,
              databaseURL.path.contains("SeqDeckPhase4."),
              ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] != nil,
              libraryPreferences !== UserDefaults.standard,
              let repository, let window = NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil }) else {
            try? driver.finish("FAIL: Actual quit acceptance requires an explicit isolated library and preferences home")
            return
        }
        do {
            driver.window = window
            await start()
            if !args.contains("--existing-backup") {
                try driver.require(try await repository.records().isEmpty && repository.latestBackup() == nil, "New isolated quit library has no records or backup")
                let source = libraryDirectory.appendingPathComponent("quit-input.fasta")
                try Data(">Quit acceptance\nACGTTGCAACGTTGCA\n".utf8).write(to: source)
                await importURLs([source], destination: nil)
            }
            try driver.require(try await repository.records().count == 1 && backUpOnQuit, "Real quit backup is enabled for exactly one synthetic record")
            try driver.require(repository.needsBackup() == !args.contains("--existing-backup"), "Quit backup age gate matches the isolated snapshot state")
            try driver.finish("READY: native Command-Q will exercise the actual termination delegate")
            try await driver.key(12, flags: .maskCommand, to: window)
            try await driver.pause(20_000)
            throw SeqDeckError.message("Native Command-Q did not terminate")
        } catch {
            try? driver.finish("FAIL: \(error.localizedDescription)")
            backUpOnQuit = false; NSApp.terminate(nil)
        }
    }
}

/// `CGWindowListCreateImage` for this process's own windows while a menu is tracking, when the
/// main thread cannot draw (menu windows are not in `NSApp.windows` either). Looked up at run time: the symbol is deprecated in favour of
/// ScreenCaptureKit, which would need a screen-recording permission this DEBUG harness avoids.
private typealias Phase4WindowImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
private let phase4WindowImage: Phase4WindowImage? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage").map { unsafeBitCast($0, to: Phase4WindowImage.self) }

@MainActor final class Phase4Driver {
    let output: URL
    weak var window: NSWindow?
    var evidence = [String](), shots = [String]()
    /// Runs once after the next capture (for a state that must be captured before it is undone).
    var afterCapture: (() async throws -> Void)?
    init(output: URL) { self.output = output }
    func require(_ value: Bool, _ message: String, quiet: Bool = false) throws {
        guard value else { throw SeqDeckError.message(message) }
        if !quiet { evidence.append(message) }
        try? Data((message + "\n").utf8).write(to: output.appendingPathComponent("progress.txt"))
    }
    func pause(_ ms: Int = 300) async throws { try await Task.sleep(for: .milliseconds(ms)) }
    func until(_ message: String, quiet: Bool = false, _ condition: () -> Bool) async throws {
        for _ in 0..<800 where !condition() { try await pause(20) }
        try require(condition(), message, quiet: quiet)
    }
    func views<T: NSView>(_ type: T.Type, in window: NSWindow) -> [T] {
        func collect(_ view: NSView) -> [T] { ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap(collect) }
        return window.contentView.map(collect) ?? []
    }
    func focus(_ target: NSWindow) async throws {
        for attempt in 0..<400 where !NSApp.isActive || NSApp.keyWindow !== target {
            if attempt % 10 == 0 { NSApp.activate(ignoringOtherApps: true); target.makeKeyAndOrderFront(nil) }
            if attempt % 50 == 25 && !NSApp.isActive {
                let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-e", "tell application \"System Events\" to set frontmost of (first application process whose unix id is \(ProcessInfo.processInfo.processIdentifier)) to true"]
                process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
                try process.run(); await Task.detached { process.waitUntilExit() }.value
            }
            try await pause(20)
        }
        try require(NSApp.isActive && NSApp.keyWindow === target, "Native input target became key", quiet: true)
    }
    func key(_ key: UInt16, flags: CGEventFlags = [], to target: NSWindow) async throws {
        try await focus(target)
        var down = false, up = false
        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { event in
            if event.keyCode == key { if event.type == .keyDown { down = true }; if event.type == .keyUp { up = true } }
            return event
        }
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        post(key, flags: flags)
        try await until("Native key \(key) down/up delivered", quiet: true) { down && up }
        try await pause(300)
    }
    func selectMenuItem(_ title: String, in heading: String) async throws {
        // SwiftUI installs actions for menu-only commands when AppKit opens the menu.
        // Use the mounted menu bar so the accessibility client invokes that real item.
        let automation = Process()
        automation.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        automation.arguments = ["-e", """
            tell application "System Events"
                tell first application process whose unix id is \(ProcessInfo.processInfo.processIdentifier)
                    set targetMenu to menu bar item "\(heading)" of menu bar 1
                    click targetMenu
                    delay 0.2
                    click menu item "\(title)" of menu 1 of targetMenu
                end tell
            end tell
            """]
        let errors = Pipe()
        automation.standardError = errors
        automation.standardOutput = FileHandle.nullDevice
        try automation.run()
        let diagnostic = await Task.detached {
            automation.waitUntilExit()
            return String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }.value
        if automation.terminationStatus != 0 { throw SeqDeckError.message("Native \(heading) menu selection \(title): \(diagnostic)") }
        evidence.append("Native \(heading) menu selection: \(title)")
    }
    func post(_ key: UInt16, flags: CGEventFlags = []) {
        let source = CGEventSource(stateID: .privateState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
            event?.flags = flags; event?.postToPid(ProcessInfo.processInfo.processIdentifier)
        }
    }
    func type(_ text: String, in target: NSWindow) async throws {
        try await key(0, flags: .maskCommand, to: target)
        try require(target.firstResponder is NSTextView, "Annotation name has native field editor focus", quiet: true)
        let source = CGEventSource(stateID: .privateState)
        for character in text.utf16 {
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                event?.keyboardSetUnicodeString(stringLength: 1, unicodeString: [character])
                event?.postToPid(ProcessInfo.processInfo.processIdentifier)
            }
            try await pause(30)
        }
        try await pause(200)
        try require((target.firstResponder as? NSTextView)?.string == text, "Native typing replaces the annotation name with “\(text)”")
    }
    /// Moves the pointer to a point in window coordinates. SwiftUI hover follows the window
    /// server's tracking areas, so the real cursor is warped there and a mouse-moved event posted;
    /// `restorePointer()` puts it back where it was.
    func hover(_ point: NSPoint) {
        guard let window else { return }
        if savedPointer == nil { savedPointer = NSEvent.mouseLocation }
        movePointer(to: window.convertPoint(toScreen: point))
        if let event = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0) { window.sendEvent(event) }
    }
    func restorePointer() {
        if let saved = savedPointer { movePointer(to: saved); savedPointer = nil }
    }
    private var savedPointer: NSPoint?
    private func movePointer(to screen: NSPoint) {
        let global = CGPoint(x: screen.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - screen.y)
        CGWarpMouseCursorPosition(global)
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: global, mouseButton: .left)?.post(tap: .cghidEventTap)
    }
    /// The window-coordinate frame of the largest accessibility element with this label.
    func accessibilityFrame(_ title: String, in window: NSWindow) -> NSRect? {
        nodes(window).filter { label($0) == title && $0.responds(to: NSSelectorFromString("accessibilityFrame")) }
            .compactMap { ($0.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue }
            .max { $0.width * $0.height < $1.width * $1.height }
            .map { window.convertFromScreen($0) }
    }
    func attribute(_ element: NSObject, _ name: String) -> Any? {
        let selector = NSSelectorFromString(name)
        guard element.responds(to: selector) else { return nil }
        return element.perform(selector)?.takeUnretainedValue()
    }
    func nodes(_ element: Any?, depth: Int = 0) -> [NSObject] {
        guard depth < 60, let element = element as? NSObject else { return [] }
        if let window = element as? NSWindow { return nodes(window.contentView, depth: depth + 1) }
        let children = attribute(element, "accessibilityChildren") as? [Any] ?? []
        let found = children.flatMap { nodes($0, depth: depth + 1) }
        return [element] + (found.isEmpty ? ((element as? NSView)?.subviews ?? []).flatMap { nodes($0, depth: depth + 1) } : found)
    }
    func label(_ node: NSObject) -> String {
        ["accessibilityTitle", "accessibilityLabel", "accessibilityValue"].compactMap { attribute(node, $0) as? String }.first { !$0.isEmpty } ?? ""
    }
    func press(_ title: String, in window: NSWindow) throws {
        guard let button = nodes(window).first(where: { attribute($0, "accessibilityRole") as? String == "AXButton" && label($0) == title }) else {
            throw SeqDeckError.message("No mounted button “\(title)”: " + nodes(window).map { label($0) }.filter { !$0.isEmpty }.joined(separator: " | "))
        }
        let selector = NSSelectorFromString("accessibilityPerformPress")
        guard button.responds(to: selector) else { throw SeqDeckError.message("Button cannot press") }
        typealias Press = @convention(c) (AnyObject, Selector) -> Bool
        let perform = unsafeBitCast(button.method(for: selector), to: Press.self)
        try require(perform(button, selector), "Accessibility press: \(title)")
    }
    func hasText(_ text: String, in window: NSWindow?) -> Bool { nodes(window).contains { label($0).contains(text) } }
    /// Settings through its native ⌘, shortcut, on the given tab.
    func openSettings(tab: Int, label: String) async throws {
        guard let window else { return }
        func settingsWindow() -> NSWindow? { NSApp.windows.first { $0.isVisible && $0 !== window && $0.sheetParent == nil && !$0.className.contains("Popover") && !$0.className.contains("Menu") } }
        try await key(43, flags: .maskCommand, to: window)
        try await until("Settings window opened through ⌘,", quiet: true) { settingsWindow() != nil }
        guard let settings = settingsWindow() else { return }
        func tabController(_ controller: NSViewController?) -> NSTabViewController? {
            guard let controller else { return nil }
            return (controller as? NSTabViewController) ?? controller.children.lazy.compactMap(tabController).first
        }
        func descendants(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(descendants) }
        // The toolbar item a user clicks; the tab view paths are fallbacks.
        if let item = settings.toolbar?.items.first(where: { $0.label == label }), let action = item.action {
            settings.toolbar?.selectedItemIdentifier = item.itemIdentifier
            NSApp.sendAction(action, to: item.target, from: item)
        } else if let tabs = tabController(settings.contentViewController), tabs.tabViewItems.count > tab { tabs.selectedTabViewItemIndex = tab }
        else if let root = settings.contentView, let tabs = descendants(root).compactMap({ $0 as? NSTabView }).first(where: { $0.numberOfTabViewItems > tab }) { tabs.selectTabViewItem(at: tab) }
        try await pause(400)
        extra = settings
        placeSettings()
    }
    /// Keeps Settings over the main window's content after the window is resized.
    func placeSettings() {
        guard let window, let extra else { return }
        extra.setFrameTopLeftPoint(NSPoint(x: window.frame.midX - extra.frame.width / 2, y: window.frame.maxY - 90))
    }
    func closeSettings() { extra?.close(); extra = nil; window?.makeKeyAndOrderFront(nil) }
    var settingsWindow: NSWindow? { extra }
    /// A non-sheet window (Settings) drawn into captures at its on-screen offset.
    private weak var extra: NSWindow?
    func showAccessory<Content: View>(_ title: String, content: Content, accept: @escaping () -> Void) {
        guard let window else { return }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = title
        panel.isReleasedWhenClosed = false
        func finish(_ accepted: Bool) { window.endSheet(panel); panel.orderOut(nil); if accepted { accept() } }
        let host = NSHostingView(rootView: VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            Text("Acceptance host for the save panel's options · the native panel is not shown").font(.caption).foregroundStyle(.secondary)
            content
            HStack { Spacer(); Button("Cancel") { finish(false) }.keyboardShortcut(.cancelAction); Button("Export") { finish(true) }.keyboardShortcut(.defaultAction) }
        }.padding(20))
        panel.contentView = host; panel.setContentSize(host.fittingSize)
        window.beginSheet(panel)
    }
    /// Pops up a context menu, walks it with native arrow keys and captures the window with its
    /// open menus; returns how many menu windows were drawn. Menu tracking runs a private event
    /// loop that does not service the main queue, so the keys, the window-server capture and
    /// the closing Escapes come from a background thread.
    func popUp(_ menu: NSMenu, at point: NSPoint, in view: NSView, keys: [UInt16], name: String) async throws -> Int {
        try await trackMenu(keys: keys, name: name) { menu.popUp(positioning: nil, at: point, in: view) }
    }
    /// `open` starts menu tracking and returns when the menu closes.
    func trackMenu(keys: [UInt16], name: String, open: () -> Void) async throws -> Int {
        guard let window, let create = phase4WindowImage else { throw SeqDeckError.message("No window-server capture") }
        try await focus(window)
        let url = output.appendingPathComponent(name + ".png"), windowNumber = window.windowNumber
        let pid = ProcessInfo.processInfo.processIdentifier
        final class Outcome: @unchecked Sendable { let lock = NSLock(); var menus = 0; var written = false; var done = false }
        let outcome = Outcome()
        DispatchQueue.global(qos: .userInitiated).async {
            func post(_ key: UInt16) {
                let source = CGEventSource(stateID: .privateState)
                for down in [true, false] { CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)?.postToPid(pid) }
            }
            Thread.sleep(forTimeInterval: 0.6)
            for key in keys { post(key); Thread.sleep(forTimeInterval: 0.25) }
            Thread.sleep(forTimeInterval: 0.6)
            let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
            func bounds(_ entry: [String: Any]) -> CGRect? { (entry[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) } }
            let level = Int(CGWindowLevelForKey(.popUpMenuWindow))
            let menus = list.reversed().filter { $0[kCGWindowOwnerPID as String] as? Int == Int(pid) && ($0[kCGWindowLayer as String] as? Int ?? 0) >= level }
            if let main = list.first(where: { $0[kCGWindowNumber as String] as? Int == windowNumber }), let frame = bounds(main),
               let base = create(.null, 1 << 3, UInt32(windowNumber), 1 << 0 | 1 << 3)?.takeRetainedValue(),
               let context = CGContext(data: nil, width: base.width, height: base.height, bitsPerComponent: 8, bytesPerRow: 0,
                                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                let scale = CGFloat(base.width) / frame.width
                context.draw(base, in: CGRect(x: 0, y: 0, width: base.width, height: base.height))
                var drawn = 0
                for entry in menus {
                    guard let number = entry[kCGWindowNumber as String] as? Int, let rect = bounds(entry),
                          let image = create(.null, 1 << 3, UInt32(number), 1 << 0 | 1 << 3)?.takeRetainedValue() else { continue }
                    context.draw(image, in: CGRect(x: (rect.minX - frame.minX) * scale, y: (frame.maxY - rect.maxY) * scale, width: rect.width * scale, height: rect.height * scale))
                    drawn += 1
                }
                if let composite = context.makeImage(), let png = NSBitmapImageRep(cgImage: composite).representation(using: .png, properties: [:]), (try? png.write(to: url)) != nil {
                    outcome.lock.withLock { outcome.menus = drawn; outcome.written = true }
                }
            }
            for _ in 0..<(keys.contains(124) ? 2 : 1) { post(53); Thread.sleep(forTimeInterval: 0.25) }
            outcome.lock.withLock { outcome.done = true }
        }
        open()
        for _ in 0..<250 where !outcome.lock.withLock({ outcome.done }) { try await pause(20) }
        try await pause(300)
        let (written, menus) = outcome.lock.withLock { (outcome.written, outcome.menus) }
        guard written else { throw SeqDeckError.message("Menu capture \(name) was not written") }
        if !shots.contains(name + ".png") { shots.append(name + ".png") }
        print("Captured \(name).png")
        return menus
    }
    /// The window with its sheets (and Settings, when open) drawn at their on-screen offsets.
    func capture(_ name: String) throws {
        guard let window else { throw SeqDeckError.message("No capture window") }
        func bitmap(_ window: NSWindow) -> NSBitmapImageRep? {
            guard let view = window.contentView?.superview else { return nil }
            view.layoutSubtreeIfNeeded()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
            view.cacheDisplay(in: view.bounds, to: rep); return rep
        }
        guard let base = bitmap(window), let canvas = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: base.pixelsWide, pixelsHigh: base.pixelsHigh, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { throw SeqDeckError.message("No bitmap") }
        canvas.size = window.frame.size
        guard let context = NSGraphicsContext(bitmapImageRep: canvas) else { throw SeqDeckError.message("No graphics context") }
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
        base.draw(in: NSRect(origin: .zero, size: window.frame.size))
        var overlays = NSApp.windows.filter { $0 !== window && $0.isVisible && ($0.sheetParent != nil || $0 === NSApp.modalWindow) }
        if let extra, extra.isVisible { overlays.insert(extra, at: 0) }
        for overlay in overlays {
            if let rep = bitmap(overlay) { rep.draw(in: NSRect(x: overlay.frame.minX - window.frame.minX, y: overlay.frame.minY - window.frame.minY, width: overlay.frame.width, height: overlay.frame.height)) }
        }
        NSGraphicsContext.restoreGraphicsState()
        let file = name + ".png"
        guard let png = canvas.representation(using: .png, properties: [:]) else { throw SeqDeckError.message("PNG encoding") }
        try png.write(to: output.appendingPathComponent(file)); shots.append(file); print("Captured \(file)")
    }
    func finish(_ status: String) throws {
        try Data((status + "\n" + evidence.joined(separator: "\n") + "\n\nScreenshots (\(shots.count)):\n" + shots.joined(separator: "\n") + "\n").utf8).write(to: output.appendingPathComponent("result.txt"))
    }
}

/// Deterministic synthetic fixtures. pP4-Exchange (circular, 900 bp) has a 100 codon CDS
/// at 31..330, EcoRI at 401 and BamHI at 601, a feature clipped by the 46..210 selection
/// and one whose /rpt_unit_range coordinates make it unexportable as a clipped region.
private enum Phase4Fixture {
    static let dna: String = {
        var state: UInt64 = 42
        var bytes = (0..<900).map { _ -> UInt8 in state = state &* 6364136223846793005 &+ 1; return Array("ACGT".utf8)[Int(state >> 33) % 4] }
        let cds = Array(("ATG" + String(repeating: "GCT", count: 98) + "TAA").utf8)
        bytes.replaceSubrange(30..<330, with: cds)
        bytes.replaceSubrange(400..<406, with: Array("GAATTC".utf8))
        bytes.replaceSubrange(600..<606, with: Array("GGATCC".utf8))
        return String(decoding: bytes, as: UTF8.self)
    }()
    /// A missense read: base 62 (codon 11 of the CDS) C→A turns Ala into Asp.
    static let query: String = { var bytes = Array(dna.utf8); bytes[61] = 65; return String(decoding: bytes, as: UTF8.self) }()
    /// A read with three bases inserted after reference base 450.
    static let indel: String = { var bytes = Array(dna.utf8); bytes.insert(contentsOf: Array("TTT".utf8), at: 450); return String(decoding: bytes, as: UTF8.self) }()
    static func genbank(_ dna: String) -> String {
        "LOCUS       pP4-Exchange 900 bp DNA circular SYN 01-JAN-2026\nDEFINITION  Synthetic Phase 4 acceptance.\nFEATURES             Location/Qualifiers\n"
        + "     CDS             31..330\n                     /label=\"Phase4 CDS\"\n                     /codon_start=1\n"
        + "     misc_feature    40..100\n                     /label=\"Clipped left\"\n"
        + "     misc_feature    100..250\n                     /label=\"Coordinate qualifier\"\n                     /rpt_unit_range=\"110..130\"\n"
        + "ORIGIN\n        1 " + dna.lowercased() + "\n//\n"
    }
    /// A SnapGene file built packet by packet: circular double-stranded DNA with a Dam flag,
    /// primers and notes packets (kept only in the original) and one feature.
    static func snapGene() -> Data {
        func packet(_ type: UInt8, _ body: [UInt8]) -> [UInt8] { let n = UInt32(body.count); return [type, UInt8(n >> 24), UInt8(n >> 16 & 255), UInt8(n >> 8 & 255), UInt8(n & 255)] + body }
        return Data(packet(9, Array("SnapGene".utf8) + [0, 1, 0, 15, 0, 19])
                    + packet(0, [0x07] + Array("ACGTTGCAACGTGGATCC".utf8))
                    + packet(5, Array("<Primers/>".utf8))
                    + packet(6, Array("<Notes><Description>Synthetic notes</Description></Notes>".utf8))
                    + packet(10, Array("<Features><Feature name=\"Snap feature\" directionality=\"1\" type=\"misc_feature\"><Segment range=\"2-10\" color=\"#33aa66\" type=\"standard\"/></Feature></Features>".utf8)))
    }
}
#endif
