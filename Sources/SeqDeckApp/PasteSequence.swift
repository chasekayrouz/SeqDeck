import AppKit
import SwiftUI
import SeqDeckCore

/// Where a pasted, duplicated or saved sequence goes.
enum RecordDestination: Hashable {
    /// A folder, or the repository root (nil).
    case folder(String?)
    case scratchpad
    /// An unsaved scratch tab (paste only).
    case scratchTab
}

/// Text input for creating records or editing pasted scratch input.
struct PasteSequenceRequest: Identifiable {
    enum Mode: Equatable {
        case create
        case editScratchTab(String)
    }
    let id = UUID()
    let mode: Mode
    var text = ""
    var name = ""
    var topology = Topology.unknown
    var destination: RecordDestination
    var scratchTabID: String? {
        switch mode { case .create: return nil; case .editScratchTab(let id): return id }
    }
}

extension AppModel {
    /// The folder being viewed, or the Scratchpad when it is shown.
    var currentDestination: RecordDestination { inScratchpad ? .scratchpad : .folder(importDestination) }

    func showPasteNewSequence(into destination: RecordDestination? = nil) {
        guard repository != nil, !quitBackupRunning, !sheetsLocked, !importPresentationBlocked else { return }
        pasteSequence = PasteSequenceRequest(mode: .create, destination: destination ?? currentDestination)
    }

    /// New Sequence from Paste: the exact text becomes the import of every new record, in one
    /// transaction and one library Undo step (Undo moves them to Trash).
    func createPastedRecords(_ text: String, name: String?, topology: Topology?, destination: RecordDestination) async throws -> [String] {
        guard canMutate, let repository else { throw SeqDeckError.message("SeqDeck is busy. Try again in a moment; nothing was created.") }
        let folder: String?
        switch destination {
        case .folder(let id): folder = id
        case .scratchpad: folder = nil
        case .scratchTab: throw SeqDeckError.message("A scratch tab is not stored. Nothing was created.")
        }
        busy = true
        defer { busy = false }
        let ids = try await repository.createRecords(pastedText: text, name: name, declaredTopology: topology, folderID: folder,
                                                     scratch: destination == .scratchpad)
        // The records exist even if reading their placements fails; Undo is then unavailable.
        if let placements = try? await repository.recordPlacements(ids: ids) {
            libraryUndo.record(LibraryChange.creation(LibraryChange.pasteTitle, placements: placements))
        }
        let place = destination == .scratchpad ? "the Scratchpad" : folderDisplayPath(folder)
        message = "Created \(ids.count) sequence\(ids.count == 1 ? "" : "s") in \(place) · Undo moves \(ids.count == 1 ? "it" : "them") to Trash"
        library.didCommit(from: self, ids: Set(ids))
        await refresh()
        selection = Set(ids).intersection(Set(records.map(\.id)))
        return ids
    }
}

/// Destination menu: the root, every folder, the Scratchpad and (for pastes) a scratch tab.
struct DestinationPicker: View {
    @ObservedObject var model: AppModel
    @Binding var selection: RecordDestination
    var allowsScratchTab = false
    /// Marks the original's place when duplicating.
    var original: RecordDestination?
    var body: some View {
        Picker("Destination", selection: $selection) {
            Label(title(.folder(nil), "Repository Root"), systemImage: "tray").tag(RecordDestination.folder(nil))
            ForEach(folders, id: \.id) { folder in
                Label(title(.folder(folder.id), folder.path), systemImage: "folder").tag(RecordDestination.folder(folder.id))
            }
            Divider()
            Label(title(.scratchpad, "Scratchpad"), systemImage: "scribble.variable").tag(RecordDestination.scratchpad)
            if allowsScratchTab {
                Label("New Scratch Tab (unsaved)", systemImage: "square.dashed").tag(RecordDestination.scratchTab)
            }
        }
    }
    private var folders: [(id: String, path: String)] {
        model.folders.map { ($0.id, model.folderDisplayPath($0.id)) }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }
    private func title(_ destination: RecordDestination, _ name: String) -> String {
        destination == original ? name + " (same as original)" : name
    }
}

/// Paste or type FASTA, GenBank or plain DNA. The text is parsed off the main thread as you
/// type with the same rules the repository applies, and nothing is stored until you confirm.
struct PasteSequenceSheet: View {
    @ObservedObject var model: AppModel
    let request: PasteSequenceRequest
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var name: String
    @State private var topology: Topology
    @State private var destination: RecordDestination
    @State private var parsed: Result<PastedText, Error>?
    @State private var parsedText: String?
    @State private var failure: String?
    @State private var working = false
    @FocusState private var editorFocused: Bool

    init(model: AppModel, request: PasteSequenceRequest) {
        self.model = model
        self.request = request
        _text = State(initialValue: request.text)
        _name = State(initialValue: request.name)
        _topology = State(initialValue: request.topology)
        _destination = State(initialValue: request.destination)
    }

    private var pasted: PastedText? { parsedText == text ? (try? parsed?.get()) : nil }
    private var count: Int { pasted?.items.count ?? 0 }
    private var scratchMode: Bool { request.scratchTabID != nil }
    private var editing: Bool { if case .editScratchTab = request.mode { return true }; return false }
    private var toTab: Bool { destination == .scratchTab }

    private var title: String {
        switch request.mode {
        case .create: return toTab ? "New Scratch Tab" : "New Sequence from Paste"
        case .editScratchTab: return "Edit Scratch Tab"
        }
    }
    private var subtitle: String {
        switch request.mode {
        case .create where toTab: return "An unsaved tab for quick viewing and analysis. Nothing is stored until you save it."
        case .create: return "The pasted text is kept exactly as the new record’s import."
        case .editScratchTab: return "Changes apply to this unsaved tab only."
        }
    }
    private var actionTitle: String {
        switch request.mode {
        case .editScratchTab: return "Update Tab"
        case .create where toTab: return "Open Scratch Tab"
        case .create: return count > 1 ? "Create \(count.formatted()) Sequences" : "Create Sequence"
        }
    }
    /// Why the primary action is unavailable ("" when the status line already says), or nil.
    private var blocked: String? {
        guard let pasted else { return "" }
        if (toTab || scratchMode) && pasted.items.count != 1 { return "A scratch tab holds one sequence; this text has \(pasted.items.count.formatted())." }
        if !toTab && !model.canMutate { return "SeqDeck is busy." }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: toTab ? "square.dashed" : "doc.on.clipboard").font(.system(size: 24)).foregroundStyle(toTab ? .orange : .teal)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline)
                    Text(subtitle).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            editor
            status
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Name").gridColumnAlignment(.trailing)
                    TextField(namePlaceholder, text: $name).textFieldStyle(.roundedBorder).disabled(count > 1)
                }
                GridRow {
                    Text("Topology")
                    VStack(alignment: .leading, spacing: 4) {
                        // GenBank shows its own LOCUS topology, which cannot be overridden.
                        Picker("Topology", selection: pasted?.format == .genBank ? .constant(pasted?.items.first?.topology ?? .unknown) : $topology) {
                            Text("Unknown").tag(Topology.unknown)
                            Text("Linear").tag(Topology.linear)
                            Text("Circular").tag(Topology.circular)
                        }.pickerStyle(.segmented).labelsHidden().fixedSize().disabled(pasted?.format == .genBank)
                        Text(topologyNote).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if !editing {
                    GridRow {
                        Text("Destination")
                        DestinationPicker(model: model, selection: $destination, allowsScratchTab: request.mode == .create)
                            .labelsHidden().frame(maxWidth: 340, alignment: .leading)
                    }
                }
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.red)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Paste from Clipboard") { if let value = NSPasteboard.general.string(forType: .string) { text = value } }
                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(working)
                Button(actionTitle) { commit() }
                    .keyboardShortcut(.defaultAction).disabled(blocked != nil || working)
                    .help(blocked.flatMap { $0.isEmpty ? nil : $0 } ?? "\(actionTitle) (⌘↩)")
                // ⌘↩ commits while typing in the text area, where Return adds a line.
                Button("") { commit() }.keyboardShortcut(.return, modifiers: .command).disabled(blocked != nil || working)
                    .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
            }
        }
        .padding(20).frame(width: 620)
        .frame(minHeight: 540)
        .onAppear { editorFocused = true }
        .task {
            // Start with clipboard DNA, FASTA or GenBank when it parses (checked off the main
            // thread); never with other text.
            guard text.isEmpty, request.mode == .create, let value = NSPasteboard.general.string(forType: .string),
                  value.utf8.count <= 1_000_000 else { return }
            let usable = await Task.detached(priority: .userInitiated) { (try? PastedText.parse(value)) != nil }.value
            if usable && text.isEmpty { text = value }
        }
        .task(id: text) {
            if parsedText != nil { try? await Task.sleep(for: .milliseconds(text.utf8.count > 100_000 ? 250 : 90)) }
            guard !Task.isCancelled else { return }
            let input = text
            let result = await Task.detached(priority: .userInitiated) { Result { try PastedText.parse(input) } }.value
            guard !Task.isCancelled, input == text else { return }
            parsed = result; parsedText = input; failure = nil
        }
    }

    private var editor: some View {
        TextEditor(text: $text)
            .font(.system(size: 12, design: .monospaced))
            .autocorrectionDisabled()
            .focused($editorFocused)
            .scrollContentBackground(.hidden)
            .padding(6)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text("Paste or type DNA, FASTA or GenBank text")
                        .font(.system(size: 12, design: .monospaced)).foregroundStyle(.tertiary)
                        .padding(.horizontal, 11).padding(.vertical, 6).allowsHitTesting(false)
                }
            }
            .frame(minHeight: 180, maxHeight: .infinity)
    }

    @ViewBuilder private var status: some View {
        HStack(spacing: 6) {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("FASTA (one or more records), GenBank, or plain IUPAC DNA. Whitespace and line numbers are ignored and counted.")
                    .foregroundStyle(.secondary)
            } else if parsedText != text {
                ProgressView().controlSize(.mini); Text("Checking…").foregroundStyle(.secondary)
            } else if case .failure(let error)? = parsed {
                Label(error.localizedDescription, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    .textSelection(.enabled)
            } else if let pasted {
                Label(Self.describe(pasted), systemImage: "checkmark.circle.fill").foregroundStyle(.secondary)
                    .symbolRenderingMode(.multicolor)
                if let blocked, !blocked.isEmpty { Text(blocked).foregroundStyle(.orange) }
            }
        }
        .font(.callout).lineLimit(3).fixedSize(horizontal: false, vertical: true)
        .frame(minHeight: 18, alignment: .leading)
    }

    private var namePlaceholder: String {
        guard let pasted else { return "Name" }
        if pasted.items.count > 1 { return "Names come from the FASTA headers" }
        if pasted.format == .raw { return toTab || scratchMode ? "Scratch \(model.scratchTabCount + 1)" : PastedText.defaultName }
        return pasted.items.first?.name ?? "Name"
    }

    private var topologyNote: String {
        if let pasted, pasted.format == .genBank {
            let topology = pasted.items.first?.topology ?? .unknown
            return "From the LOCUS line: \(topology == .unknown ? "not stated" : topology.rawValue)."
        }
        return "FASTA and plain DNA do not establish topology. Choose Linear or Circular only if you know it."
    }

    static func describe(_ pasted: PastedText) -> String {
        let total = pasted.items.reduce(0) { $0 + $1.length }
        var parts = [pasted.format.rawValue]
        if pasted.items.count == 1, let item = pasted.items.first {
            if pasted.format != .raw { parts.append("“\(item.name)”") }
            parts.append("\(item.length.formatted()) bp")
            if item.featureCount > 0 { parts.append("\(item.featureCount.formatted()) feature\(item.featureCount == 1 ? "" : "s")") }
        } else {
            parts.append("\(pasted.items.count.formatted()) sequences · \(total.formatted()) bp in total")
        }
        var ignored = [String]()
        if pasted.removedWhitespace > 0 { ignored.append("\(pasted.removedWhitespace.formatted()) whitespace character\(pasted.removedWhitespace == 1 ? "" : "s")") }
        if pasted.removedDigits > 0 { ignored.append("\(pasted.removedDigits.formatted()) digit\(pasted.removedDigits == 1 ? "" : "s")") }
        if !ignored.isEmpty { parts.append("ignored " + ignored.joined(separator: " and ")) }
        return parts.joined(separator: " · ")
    }

    private func commit() {
        guard blocked == nil, !working, let pasted else { return }
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosenName: String? = count == 1 && !typed.isEmpty ? name : nil
        let declared: Topology? = pasted.takesDeclaredTopology ? topology : nil
        failure = nil
        switch (request.mode, destination) {
        case (.create, .scratchTab):
            do { try model.openScratchTab(pasted, text: text, name: chosenName, topology: topology); dismiss() }
            catch { failure = error.localizedDescription }
        case (.editScratchTab(let id), _):
            do { try model.updateScratchTab(id, pasted: pasted, text: text, name: chosenName, topology: topology); dismiss() }
            catch { failure = error.localizedDescription }
        case (.create, let destination):
            working = true
            Task {
                defer { working = false }
                do {
                    let ids = try await model.createPastedRecords(text, name: chosenName, topology: declared, destination: destination)
                    dismiss()
                    if let first = ids.first { await model.open(first) }
                } catch { failure = "Nothing was created. " + error.localizedDescription }
            }
        }
    }
}

/// Paste and Duplicate sheets attach once per window.
struct RecordCreationSheets: ViewModifier {
    @ObservedObject var model: AppModel
    func body(content: Content) -> some View {
        content
            .sheet(item: $model.scratchDetails, onDismiss: { model.flushPendingOpens() }) { request in ScratchDetailsSheet(model: model, request: request) }
            .sheet(item: $model.pasteSequence, onDismiss: { model.flushPendingOpens() }) { request in PasteSequenceSheet(model: model, request: request) }
            .sheet(item: $model.duplicateRequest, onDismiss: { model.flushPendingOpens() }) { request in DuplicateRecordSheet(model: model, request: request) }
    }
}

/// File menu: New Scratch Tab… and Paste New Sequence…
struct NewSequenceMenuItems: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Button("New Scratch Tab…") { model.showPasteNewSequence(into: .scratchTab) }
            .keyboardShortcut("n").disabled(model.repository == nil || model.quitBackupRunning || model.sheetsLocked || model.pasteSequence != nil)
        Button("Paste New Sequence…") { model.showPasteNewSequence() }
            .keyboardShortcut("n", modifiers: [.command, .control]).disabled(!model.canMutate || model.pasteSequence != nil)
    }
}
