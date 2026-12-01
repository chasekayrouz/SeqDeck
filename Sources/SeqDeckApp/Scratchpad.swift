import AppKit
import SwiftUI
import SeqDeckCore

/// An unsaved tab and its session-only Undo history.
struct ScratchTab {
    static let prefix = "scratch:"
    struct Content {
        let sequence: ScratchSequence
        let pastedText: String?
        var formatLabel: String {
            if pastedText != nil, sequence.format == .fasta, sequence.record.originalHeader.isEmpty { return "Plain sequence" }
            return sequence.format.rawValue
        }
    }
    struct Edit {
        let name: String
        let before: Content
        let after: Content
    }
    var content: Content
    var record: DNARecord { content.sequence.record }
    var topology: Topology { record.topology }
    var takesTopology: Bool { content.sequence.takesDeclaredTopology && record.features.isEmpty }
    let number: Int
    var revision = UUID()
    var undo: [Edit] = []
    var redo: [Edit] = []
    var saving = false
    static func isScratchID(_ id: String?) -> Bool { id?.hasPrefix(prefix) == true }
}

extension AppModel {
    static let scratchpadLocation = "scratchpad"

    // MARK: Scratchpad location

    /// Viewing the Scratchpad (not a global search).
    var inScratchpad: Bool { !globalSearch && location == Self.scratchpadLocation }

    /// Where a record lives, for display: a folder path, "Scratchpad", or an unsaved tab.
    func placementPath(_ summary: RecordSummary) -> String {
        if isScratchTab(summary.id) { return "Unsaved scratch tab" }
        return summary.isScratch ? "Scratchpad" : folderDisplayPath(summary.folderID)
    }

    /// Appended to empty-listing details outside the Scratchpad, which no other location lists.
    func withScratchpadHint(_ detail: String?) -> String? {
        let count = folderCounts.scratch
        guard count > 0, !inScratchpad, !inTrash else { return detail }
        let hint = "\(count.formatted()) Scratchpad sequence\(count == 1 ? " is" : "s are") listed only in the Scratchpad."
        return detail.map { $0 + " " + hint } ?? hint
    }

    // MARK: Discard Scratchpad

    /// Confirms the exact set of live Scratchpad records, then moves them all to Trash in one
    /// undoable step. Nothing is deleted.
    func promptDiscardScratchpad() {
        guard canMutate, let repository else { return }
        Task {
            do {
                let ids = try await repository.records(matching: LibraryQuery(scratchpad: .only)).map(\.id)
                guard !ids.isEmpty else { message = "The Scratchpad is empty"; return }
                let alert = NSAlert()
                alert.messageText = "Discard the Scratchpad?"
                alert.informativeText = "\(ids.count == 1 ? "Its sequence moves" : "All \(ids.count.formatted()) of its sequences move") to Trash, where you can restore them to the Scratchpad. Edit ▸ Undo also brings them back. Nothing is deleted."
                alert.addButton(withTitle: "Move \(ids.count.formatted()) to Trash")
                alert.addButton(withTitle: "Cancel")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                await discardScratchpad(ids)
            } catch { self.error = error.localizedDescription }
        }
    }

    func discardScratchpad(_ ids: [String]) async {
        guard canMutate, let repository, !library.draftBlocksTrash(ids, from: self) else { return }
        busy = true
        defer { busy = false }
        do {
            let change = try await repository.discardScratchpad(expecting: ids)
            libraryUndo.record(change)
            library.didCommit(from: self, ids: Set(ids))
            // As Move to Trash does: their tabs and annotation history end.
            for id in ids { close(id) }
            message = "Moved \(ids.count.formatted()) Scratchpad sequence\(ids.count == 1 ? "" : "s") to Trash · Undo restores them"
            await refresh()
        } catch { self.error = error.localizedDescription }
    }

    /// Move to Library…: the Move sheet; moving a Scratchpad record into a folder or the root ends its membership.
    func promptMoveToLibrary(_ ids: [String]) {
        guard canMutate, !ids.isEmpty else { return }
        moveRequest = MoveRequest(target: .records(ids), title: "Move \(ids.count == 1 ? "1 sequence" : "\(ids.count.formatted()) sequences") from the Scratchpad to the Library")
    }

    // MARK: Scratch tabs

    func isScratchTab(_ id: String?) -> Bool { id.map { scratchTabs[$0] != nil } ?? false }
    var activeIsScratch: Bool { isScratchTab(activeID) }

    func showEditScratchTab(_ id: String) {
        guard let tab = scratchTabs[id], !tab.saving, !sheetsLocked, !importPresentationBlocked else { return }
        if let text = tab.content.pastedText, tab.record.features == tab.content.sequence.originalFeatures {
            pasteSequence = PasteSequenceRequest(mode: .editScratchTab(id), text: text, name: tab.record.summary.name,
                                                 topology: tab.topology, destination: .scratchTab)
        } else {
            scratchDetails = ScratchDetailsRequest(recordID: id, name: tab.record.summary.name,
                                                   destination: nil, closing: false)
        }
    }

    func showSaveScratchTab(_ id: String, closing: Bool = false) {
        guard canMutate, let tab = scratchTabs[id], !tab.saving, !importPresentationBlocked else { return }
        scratchDetails = ScratchDetailsRequest(recordID: id, name: tab.record.summary.name,
                                               destination: .folder(importDestination), closing: closing)
    }

    var canOpenScratchFiles: Bool { canMutate && !importPresentationBlocked && importReviewPending == nil }

    func promptOpenScratchFiles() {
        guard canOpenScratchFiles else { return }
        let panel = NSOpenPanel()
        panel.title = "Open Without Importing"
        panel.message = "Open FASTA, GenBank or SnapGene sequences in unsaved scratch tabs."
        panel.allowedContentTypes = ImportReview.panelTypes
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        Task { await openScratchFiles(urls) }
    }

    func openScratchFiles(_ urls: [URL]) async {
        guard canOpenScratchFiles, let repository, !urls.isEmpty else { return }
        busy = true
        defer { busy = false }
        let worker = Task.detached(priority: .userInitiated) {
            urls.map { url in
                Result {
                    try Task.checkCancellation()
                    guard url.isFileURL, !url.hasDirectoryPath else {
                        throw SeqDeckError.message("\(url.lastPathComponent): Choose a sequence file.")
                    }
                    return try ScratchSequence.read(url, idPrefix: ScratchTab.prefix)
                }
            }
        }
        let results = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
        guard !Task.isCancelled, !closingWindow, !library.restoring, !library.terminating, self.repository === repository else { return }
        var opened: [ScratchTab.Content] = []
        var failures: [String] = []
        for result in results {
            switch result {
            case .success(let sequences): opened += sequences.map { ScratchTab.Content(sequence: $0, pastedText: nil) }
            case .failure(let failure): failures.append(failure.localizedDescription)
            }
        }
        appendScratchTabs(opened)
        if !failures.isEmpty { error = "Could not open these files:\n" + failures.joined(separator: "\n") }
    }

    /// Opens a single pasted sequence. File inputs can open one tab per record.
    func openScratchTab(_ pasted: PastedText, text: String, name: String?, topology: Topology) throws {
        let id = ScratchTab.prefix + UUID().uuidString
        let fallback = pasted.format == .raw ? "Scratch \(scratchTabCount + 1)" : nil
        let sequence = try pasted.scratchSequence(id: id, name: name ?? fallback, declaredTopology: pasted.takesDeclaredTopology ? topology : .unknown)
        appendScratchTabs([ScratchTab.Content(sequence: sequence, pastedText: text)])
    }

    private func appendScratchTabs(_ contents: [ScratchTab.Content]) {
        guard !contents.isEmpty else { return }
        let records = contents.map(\.sequence.record)
        for content in contents {
            scratchTabCount += 1
            scratchTabs[content.sequence.record.id] = ScratchTab(content: content, number: scratchTabCount)
        }
        tabs += records
        activeID = records.first?.id
        for record in records { analyze(record) }
        message = "Opened \(records.count) unsaved scratch tab\(records.count == 1 ? "" : "s")"
    }

    func updateScratchTab(_ id: String, pasted: PastedText, text: String, name: String?, topology: Topology) throws {
        guard let tab = scratchTabs[id], let oldText = tab.content.pastedText, !tab.saving else {
            throw SeqDeckError.message("Only a pasted scratch tab can replace its input text.")
        }
        if oldText.utf8.elementsEqual(text.utf8) {
            try updateScratchDetails(id, name: name, topology: topology)
            return
        }
        guard tab.record.features == tab.content.sequence.originalFeatures else {
            throw SeqDeckError.message("Undo the annotation changes before replacing the pasted input.")
        }
        let sequence = try pasted.scratchSequence(id: id, name: name ?? tab.record.summary.name,
                                                  declaredTopology: pasted.takesDeclaredTopology ? topology : .unknown)
        recordScratchEdit(id, content: ScratchTab.Content(sequence: sequence, pastedText: text), name: "Edit Scratch Sequence")
    }

    func updateScratchDetails(_ id: String, name: String?, topology: Topology? = nil) throws {
        guard let tab = scratchTabs[id], !tab.saving else {
            throw SeqDeckError.message("This scratch tab is closed or being saved.")
        }
        let sequence = try tab.content.sequence.updating(name: name, topology: topology)
        guard sequence.record.summary.name != tab.record.summary.name || sequence.record.topology != tab.topology else { return }
        recordScratchEdit(id, content: ScratchTab.Content(sequence: sequence, pastedText: tab.content.pastedText), name: "Edit Scratch Details")
    }

    func setScratchTopology(_ id: String, _ topology: Topology) {
        guard scratchTabs[id]?.takesTopology == true else { return }
        do { try updateScratchDetails(id, name: nil, topology: topology) }
        catch { self.error = error.localizedDescription }
    }

    func recordScratchEdit(_ id: String, content: ScratchTab.Content, name: String, selecting featureID: String? = nil) {
        guard var tab = scratchTabs[id], !tab.saving else { return }
        tab.undo.append(ScratchTab.Edit(name: name, before: tab.content, after: content))
        tab.redo = []
        publishScratchEdit(tab, content: content, selecting: featureID)
    }

    func scratchUndoName(redo: Bool) -> String? {
        guard let id = activeID, let tab = scratchTabs[id], !tab.saving else { return nil }
        return (redo ? tab.redo : tab.undo).last?.name
    }

    func undoScratchEdit(redo: Bool) {
        guard canMutate, annotationEditor == nil, let id = activeID, var tab = scratchTabs[id], !tab.saving else { return }
        let edit: ScratchTab.Edit
        if redo {
            guard let next = tab.redo.popLast() else { return }
            edit = next
            tab.undo.append(edit)
        } else {
            guard let previous = tab.undo.popLast() else { return }
            edit = previous
            tab.redo.append(edit)
        }
        publishScratchEdit(tab, content: redo ? edit.after : edit.before)
    }

    private func publishScratchEdit(_ previous: ScratchTab, content: ScratchTab.Content, selecting featureID: String? = nil) {
        let old = previous.record, record = content.sequence.record
        guard let index = tabs.firstIndex(where: { $0.id == record.id }) else { return }
        var tab = previous
        tab.content = content
        tab.revision = UUID()
        scratchTabs[record.id] = tab
        tabs[index] = record
        let featuresChanged = old.features != record.features
        if featuresChanged || old.sha256 != record.sha256 || old.topology != record.topology {
            canvasGeneration += 1
            let selected = record.features.first { $0.id == featureID }.map {
                SequenceSelection(feature: $0, length: record.summary.length, circular: record.topology == .circular)
            }
            let dnaChanged = refreshAfterDNAChange(from: old, to: record, selecting: selected)
            if featuresChanged, !dnaChanged {
                let state = inspectionStates[record.id]?.motif
                if activeID == record.id, let state, state.visible, !state.query.isEmpty {
                    setMotifQuery(state.query, force: true)
                }
                if imageExportRecordID == record.id { cancelImageExport() }
            }
            clearImageExport(recordID: record.id)
        }
        _ = rebindComparison(record)
    }

    @discardableResult func saveScratchTab(_ id: String, name: String? = nil, to destination: RecordDestination,
                                           closing: Bool = false) async throws -> String {
        try await promoteScratchTabs([id], name: name, to: destination, closing: closing)[0]
    }

    /// Group saves either promote every requested snapshot or leave every tab open.
    @discardableResult func promoteScratchTabs(_ ids: [String], name: String? = nil, to destination: RecordDestination,
                                               closing: Bool) async throws -> [String] {
        guard canMutate, let repository else { throw SeqDeckError.message("SeqDeck is busy. Try again in a moment.") }
        guard annotationEditor.map({ !ids.contains($0.record.id) }) ?? true else {
            throw SeqDeckError.message("Finish editing the annotation first.")
        }
        let folder: String?
        switch destination {
        case .folder(let id): folder = id
        case .scratchpad: folder = nil
        case .scratchTab: throw SeqDeckError.message("Choose a Library or Scratchpad destination.")
        }
        guard !ids.isEmpty else { return [] }
        let sequences = try ids.map { id in
            guard let tab = scratchTabs[id], !tab.saving else {
                throw SeqDeckError.message("A scratch tab is closed or already being saved.")
            }
            return try tab.content.sequence.updating(name: name)
        }
        for id in ids { scratchTabs[id]?.saving = true }
        busy = true
        defer {
            busy = false
            for id in ids { scratchTabs[id]?.saving = false }
        }
        let saved = try await repository.promoteScratch(sequences, folderID: folder, scratch: destination == .scratchpad)
        let placements = saved.map { RecordPlacement(id: $0.id, name: $0.summary.name, folderID: folder, trashed: false,
                                                    scratch: $0.summary.isScratch) }
        let title = sequences.allSatisfy { !$0.isFile }
            ? LibraryChange.pasteTitle : (saved.count == 1 ? "Save Scratch Tab" : "Save Scratch Tabs")
        libraryUndo.record(.creation(title, placements: placements))
        for (id, record) in zip(ids, saved) {
            if closing {
                scratchTabs[id] = nil
                close(id)
            } else if let index = tabs.firstIndex(where: { $0.id == id }) {
                scratchTabs[id] = nil
                discardTabState(id)
                tabs[index] = record
                if activeID == id { activeID = record.id }
                analyze(record)
            }
        }
        library.didCommit(from: self, ids: Set(saved.map(\.id)))
        await refresh()
        selection = Set(saved.map(\.id)).intersection(Set(records.map(\.id)))
        let place = destination == .scratchpad ? "the Scratchpad" : folderDisplayPath(folder)
        message = "Saved to \(place) · Undo moves \(saved.count == 1 ? "it" : "them") to Trash"
        return saved.map(\.id)
    }

    /// This session's scratch tabs kept in place among tabs recovered from the repository; tabs
    /// that went missing (a backup restore clears every tab) return at the end, in creation order.
    func keepingScratchTabs(_ recovered: [DNARecord]) -> [DNARecord] {
        guard !scratchTabs.isEmpty else { return recovered }
        var byID = Dictionary(recovered.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result = [DNARecord]()
        for tab in tabs {
            if let scratch = scratchTabs[tab.id] { result.append(scratch.record) }
            else if let record = byID.removeValue(forKey: tab.id) { result.append(record) }
        }
        result += recovered.filter { byID[$0.id] != nil }
        let shown = Set(result.map(\.id))
        result += scratchTabs.values.filter { !shown.contains($0.record.id) }.sorted { $0.number < $1.number }.map(\.record)
        return result
    }

    /// A group close presents one decision, so no scratch tab can overwrite another tab's Save sheet.
    func closeTabsAskingAboutScratch(_ ids: [String]) {
        let scratch = ids.filter { isScratchTab($0) }
        guard ids.count > 1, !scratch.isEmpty else {
            for id in ids { close(id) }
            return
        }
        guard !scratch.contains(where: { scratchTabHasPendingWork($0) }) else { return }
        let alert = NSAlert()
        alert.messageText = "Save the scratch tabs before closing?"
        alert.informativeText = "This closes the selected tabs. Save to Scratchpad keeps the unsaved sequences as records."
        switch scratchChoice(alert, library: false) {
        case .scratchpad:
            guard canMutate else { return }
            Task {
                do {
                    try await promoteScratchTabs(scratch, to: .scratchpad, closing: true)
                    for id in ids where !scratch.contains(id) { close(id) }
                } catch { self.error = error.localizedDescription }
            }
        case .discard:
            for id in scratch { scratchTabs[id] = nil }
            for id in ids { close(id) }
        default: break
        }
    }

    private func scratchTabHasPendingWork(_ id: String) -> Bool {
        scratchTabs[id]?.saving == true || pasteSequence?.scratchTabID == id || scratchDetails?.recordID == id || annotationEditor?.record.id == id
    }

    /// Asks before a scratch tab closes. Returns true when it may close now (discarded).
    func confirmCloseScratchTab(_ id: String) -> Bool {
        guard let tab = scratchTabs[id] else { return true }
        guard !scratchTabHasPendingWork(id) else { return false }
        let alert = NSAlert()
        alert.messageText = "Save “\(tab.record.summary.name)” before closing it?"
        alert.informativeText = "This scratch tab exists only in memory. Save to Scratchpad keeps it as a record you can review or discard later; Discard closes it without saving."
        switch scratchChoice(alert, library: true) {
        case .scratchpad:
            guard canMutate else { message = "SeqDeck is busy. Try again in a moment; the tab is still open."; return false }
            Task { do { try await saveScratchTab(id, to: .scratchpad, closing: true) } catch { self.error = error.localizedDescription } }
            return false
        case .library:
            showSaveScratchTab(id, closing: true)
            return false
        case .discard:
            scratchTabs[id] = nil
            return true
        case .cancel: return false
        }
    }

    private enum ScratchChoice { case scratchpad, library, discard, cancel }

    private func scratchChoice(_ alert: NSAlert, library: Bool) -> ScratchChoice {
        let choices: [ScratchChoice] = library ? [.scratchpad, .library, .discard, .cancel] : [.scratchpad, .discard, .cancel]
        for choice in choices {
            switch choice {
            case .scratchpad: alert.addButton(withTitle: "Save to Scratchpad")
            case .library: alert.addButton(withTitle: "Save to Library…")
            case .discard:
                let discard = alert.addButton(withTitle: "Discard")
                discard.keyEquivalent = "d"; discard.keyEquivalentModifierMask = .command
                discard.hasDestructiveAction = true
            case .cancel: alert.addButton(withTitle: "Cancel")
            }
        }
        let index = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return choices.indices.contains(index) ? choices[index] : .cancel
    }
}

// MARK: - Views

/// Sidebar context menu for the Scratchpad.
struct ScratchpadMenuItems: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Button("Paste New Sequence…") { model.showPasteNewSequence(into: .scratchpad) }.disabled(!model.canMutate)
        Button("Import into Scratchpad…") { model.importFiles(scratch: true) }.disabled(!model.canMutate)
        Divider()
        Button("Discard Scratchpad…") { model.promptDiscardScratchpad() }.disabled(!model.canMutate || model.folderCounts.scratch == 0)
    }
}

/// Browser header controls while the Scratchpad is shown.
struct ScratchpadHeaderButtons: View {
    @ObservedObject var model: AppModel
    var body: some View {
        if model.inScratchpad {
            Button("Discard Scratchpad…") { model.promptDiscardScratchpad() }
                .controlSize(.small).disabled(model.records.isEmpty || !model.canMutate)
                .help("Move every Scratchpad sequence to Trash (undoable)")
        }
    }
}

/// The strip above an unsaved scratch tab's views: what it is, its topology, and how to keep it.
struct ScratchTabBar: View {
    @ObservedObject var model: AppModel
    let record: DNARecord
    @State private var sourceVisible = false
    var body: some View {
        // Full labels when there is room; a Save menu when the canvas is narrow.
        ViewThatFits(in: .horizontal) {
            bar(compact: false)
            bar(compact: true)
        }
        .padding(.horizontal, 12).frame(height: 40)
        .background(Color.orange.opacity(0.07))
    }

    private func bar(compact: Bool) -> some View {
        let tab = model.scratchTabs[record.id]
        return HStack(spacing: 10) {
            Image(systemName: "square.dashed").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text("Unsaved scratch tab").font(.system(size: 12, weight: .semibold))
                if !compact {
                    Text(tab.map { $0.content.formatLabel + " · " + $0.record.summary.sourceName } ?? "Sequence").font(.caption).foregroundStyle(.secondary)
                }
            }.lineLimit(1).fixedSize()
            Spacer(minLength: 8)
            if let tab {
                if tab.content.sequence.isFile {
                    Button { sourceVisible.toggle() } label: {
                        Image(systemName: tab.content.sequence.warnings.isEmpty ? "info.circle" : "exclamationmark.triangle")
                    }
                    .help("Show source and import notes")
                    .accessibilityLabel("Source and import notes")
                    .popover(isPresented: $sourceVisible) {
                        ScrollView {
                            ScratchSourceDetails(sequence: tab.content.sequence)
                                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(width: 340, height: 200)
                    }
                }
                Picker("Topology", selection: Binding(get: { tab.topology }, set: { model.setScratchTopology(record.id, $0) })) {
                    Text("Unknown").tag(Topology.unknown)
                    Text("Linear").tag(Topology.linear)
                    Text("Circular").tag(Topology.circular)
                }
                .pickerStyle(.menu).fixedSize().disabled(!tab.takesTopology)
                .help(tab.content.sequence.takesDeclaredTopology
                      ? "Declare topology for FASTA and plain DNA before adding annotations."
                      : "Topology comes from the source file or text.")
            }
            Button(compact ? "Edit…" : scratchEditTitle(tab)) { model.showEditScratchTab(record.id) }
                .disabled(tab?.saving != false || model.sheetsLocked)
            if compact {
                Menu("Save") {
                    Button("Save to Library…") { model.showSaveScratchTab(record.id) }
                    Button("Save to Scratchpad") { model.saveScratchTabNow(record.id) }
                }.fixedSize().disabled(!model.canMutate)
            } else {
                Button("Save to Scratchpad") { model.saveScratchTabNow(record.id) }.disabled(!model.canMutate)
                    .help("Keep it as a Scratchpad record (hidden from All Sequences)")
                Button("Save to Library…") { model.showSaveScratchTab(record.id) }.disabled(!model.canMutate)
                    .help("Choose a name and folder")
            }
        }.controlSize(.small)
    }
}

/// Replaces the folder, source and identity rows in the inspector for an unsaved tab.
struct ScratchTabInspectorNote: View {
    @ObservedObject var model: AppModel
    let record: DNARecord
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Unsaved scratch tab", systemImage: "square.dashed").font(.system(size: 12, weight: .semibold)).foregroundStyle(.orange)
            if let tab = model.scratchTabs[record.id] {
                ScratchSourceDetails(sequence: tab.content.sequence)
            }
            HStack {
                Button("Save to Scratchpad") { model.saveScratchTabNow(record.id) }
                Button("Save to Library…") { model.showSaveScratchTab(record.id) }
            }.controlSize(.small).disabled(!model.canMutate)
        }
    }
}

/// Tab context menu items: saving a scratch tab, or duplicating a saved record.
struct TabRecordMenuItems: View {
    @ObservedObject var model: AppModel
    let record: DNARecord
    var body: some View {
        if model.isScratchTab(record.id) {
            Button("Save to Library…") { model.showSaveScratchTab(record.id) }.disabled(!model.canMutate)
            Button("Save to Scratchpad") { model.saveScratchTabNow(record.id) }.disabled(!model.canMutate)
            Button(scratchEditTitle(model.scratchTabs[record.id])) { model.showEditScratchTab(record.id) }
                .disabled(model.scratchTabs[record.id]?.saving != false || model.sheetsLocked)
        } else {
            Button("Duplicate…") { model.promptDuplicate(record.id) }.disabled(!model.canDuplicate(record.id))
        }
    }
}

private func scratchEditTitle(_ tab: ScratchTab?) -> String {
    guard let tab, tab.content.pastedText != nil, tab.record.features == tab.content.sequence.originalFeatures else {
        return "Rename Scratch Tab…"
    }
    return "Edit Sequence…"
}

struct ScratchDetailsRequest: Identifiable {
    let id = UUID()
    let recordID: String
    let name: String
    let destination: RecordDestination?
    let closing: Bool
}

struct ScratchDetailsSheet: View {
    @ObservedObject var model: AppModel
    let request: ScratchDetailsRequest
    @State private var name: String
    @State private var destination: RecordDestination
    @State private var failure: String?
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, request: ScratchDetailsRequest) {
        self.model = model
        self.request = request
        _name = State(initialValue: request.name)
        _destination = State(initialValue: request.destination ?? .folder(nil))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.destination == nil ? "Rename Scratch Tab" : "Save Scratch Tab").font(.headline)
            TextField("Name", text: $name)
            if request.destination != nil, let tab = model.scratchTabs[request.recordID] {
                Text("\(tab.record.summary.length.formatted()) bp · \(tab.record.topology.rawValue.capitalized) · \(tab.record.features.count.formatted()) annotations")
                    .foregroundStyle(.secondary)
                ScrollView {
                    ScratchSourceDetails(sequence: tab.content.sequence)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 140)
                Text("Saves the current annotations with the original input bytes.")
                    .font(.callout).foregroundStyle(.secondary)
                DestinationPicker(model: model, selection: $destination)
            }
            if let failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button(request.destination == nil ? "Rename" : "Save", action: commit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || !model.canMutate || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20).frame(width: 460)
        .interactiveDismissDisabled(saving)
    }

    private func commit() {
        if request.destination == nil {
            do { try model.updateScratchDetails(request.recordID, name: name); dismiss() }
            catch { failure = error.localizedDescription }
            return
        }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await model.saveScratchTab(request.recordID, name: name == request.name ? nil : name,
                                               to: destination, closing: request.closing)
                dismiss()
            } catch { failure = error.localizedDescription }
        }
    }
}

private struct ScratchSourceDetails: View {
    let sequence: ScratchSequence
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(sequence.filename).fontWeight(.medium)
            if sequence.count > 1 { Text("Record \(sequence.index + 1) of \(sequence.count) · saving retains the entire source file") }
            if !sequence.record.originalHeader.isEmpty, sequence.record.originalHeader != sequence.filename {
                Text(sequence.record.originalHeader).textSelection(.enabled)
            }
            if sequence.format == .genBank {
                Text("GenBank headers outside the modeled metadata stay in the source bytes. Unresolved locations keep their source text.")
            } else if sequence.format == .snapGene {
                Text("SnapGene rich text, segment names and other unmodeled details stay in the original file. See SeqDeck Help for conversion limits.")
            }
            ForEach(Array(sequence.warnings.enumerated()), id: \.offset) { _, warning in
                Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
        }
        .font(.caption).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

extension AppModel {
    func saveScratchTabNow(_ id: String) {
        Task {
            do {
                try await saveScratchTab(id, to: .scratchpad)
            } catch { self.error = error.localizedDescription }
        }
    }
}
