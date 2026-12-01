import SwiftUI
import SeqDeckCore

/// Duplicate…: a new record whose first version copies the current version of `source`.
struct DuplicateRequest: Identifiable {
    let id = UUID()
    let source: RecordSummary
    /// Where the original lives, the default destination.
    var original: RecordDestination { source.isScratch ? .scratchpad : .folder(source.folderID) }
}

extension AppModel {
    private func summary(for id: String) -> RecordSummary? {
        records.first { $0.id == id } ?? tabs.first { $0.id == id }?.summary
    }

    /// What File ▸ Duplicate… copies: the active tab's record, else a single library selection.
    /// Nothing while an unsaved scratch tab is shown.
    var duplicateTarget: String? {
        if let id = activeID { return isScratchTab(id) ? nil : id }
        return selection.count == 1 ? selection.first : nil
    }

    func canDuplicate(_ id: String?) -> Bool {
        guard canMutate, let id, !isScratchTab(id), let summary = summary(for: id) else { return false }
        return summary.deletedAt == nil
    }

    func promptDuplicate(_ id: String? = nil) {
        guard let id = id ?? duplicateTarget, canDuplicate(id), !importPresentationBlocked, let summary = summary(for: id) else { return }
        duplicateRequest = DuplicateRequest(source: summary)
    }

    /// Copies the current version (DNA, topology, metadata, notes and features with new IDs) and
    /// opens the copy. Library Undo moves the copy to Trash; the original never changes.
    func duplicateRecord(_ request: DuplicateRequest, name: String, destination: RecordDestination) async throws {
        guard canMutate, let repository else { throw SeqDeckError.message("SeqDeck is busy. Try again in a moment; nothing was created.") }
        let folder: String?
        switch destination {
        case .folder(let id): folder = id
        case .scratchpad: folder = nil
        case .scratchTab: throw SeqDeckError.message("Choose a folder or the Scratchpad. Nothing was created.")
        }
        busy = true
        let id: String
        do {
            defer { busy = false }
            id = try await repository.duplicateRecord(id: request.source.id, name: name, folderID: folder, scratch: destination == .scratchpad)
            if let placements = try? await repository.recordPlacements(ids: [id]) {
                libraryUndo.record(LibraryChange.creation(LibraryChange.duplicateTitle, placements: placements))
            }
            library.didCommit(from: self, ids: [id])
            await refresh()
            selection = Set([id]).intersection(Set(records.map(\.id)))
        }
        await open(id)
        message = "Duplicated “\(request.source.name)” · Undo moves the copy to Trash"
    }
}

struct DuplicateRecordSheet: View {
    @ObservedObject var model: AppModel
    let request: DuplicateRequest
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var destination: RecordDestination
    @State private var failure: String?
    @State private var working = false
    @FocusState private var nameFocused: Bool

    init(model: AppModel, request: DuplicateRequest) {
        self.model = model
        self.request = request
        _name = State(initialValue: request.source.name + " copy")
        _destination = State(initialValue: request.original)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "plus.square.on.square").font(.system(size: 24)).foregroundStyle(.teal)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Duplicate “\(request.source.name)”").font(.headline).lineLimit(2)
                    Text("The copy starts its own history with the current DNA, topology, features, metadata and notes. Its history names this record as its origin; the original is not changed.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Name").gridColumnAlignment(.trailing)
                    TextField("Name", text: $name).textFieldStyle(.roundedBorder).focused($nameFocused)
                }
                GridRow {
                    Text("Destination")
                    DestinationPicker(model: model, selection: $destination, original: request.original).labelsHidden().frame(maxWidth: 340, alignment: .leading)
                }
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.red)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Duplicate") { commit() }.keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || working || !model.canMutate)
            }
        }
        .padding(20).frame(width: 480)
        .onAppear { nameFocused = true }
    }

    private func commit() {
        working = true
        failure = nil
        Task {
            defer { working = false }
            do {
                try await model.duplicateRecord(request, name: name, destination: destination)
                dismiss()
            } catch { failure = "Nothing was created. " + error.localizedDescription }
        }
    }
}

/// Library context menu items for the clicked records.
struct RecordCopyMenuItems: View {
    @ObservedObject var model: AppModel
    let ids: Set<String>
    var body: some View {
        Button("Duplicate…") { if let id = ids.first { model.promptDuplicate(id) } }
            .disabled(ids.count != 1 || !model.canDuplicate(ids.first))
        if model.records.contains(where: { $0.isScratch && $0.deletedAt == nil && ids.contains($0.id) }) {
            Button("Move to Library…") { model.promptMoveToLibrary(model.records.filter { ids.contains($0.id) }.map(\.id)) }
                .disabled(!model.canMutate)
        }
    }
}

/// File ▸ Duplicate… (⌘D).
struct DuplicateMenuItem: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Button("Duplicate…") { model.promptDuplicate() }
            .keyboardShortcut("d").disabled(!model.canDuplicate(model.duplicateTarget) || model.duplicateRequest != nil)
    }
}

extension RecordHistoryState {
    /// "Duplicated from “name” version N", read from the record's origin link and the source's history.
    func loadOrigin() async {
        guard let repository, summaries.last?.kind == .duplicate else { return }
        do {
            guard let link = try await repository.recordLinks(recordID: recordID).first(where: { $0.kind == .duplicate }) else { return }
            let source = try await repository.versionSummaries(recordID: link.sourceRecordID).first { $0.id == link.sourceVersionID }
            duplicateOrigin = source.map { "Duplicated from “\($0.name)” version \($0.number)" } ?? "Duplicated from another record"
        } catch { duplicateOrigin = nil }
    }
}
