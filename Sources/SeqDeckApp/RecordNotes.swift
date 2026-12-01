import SwiftUI
import SeqDeckCore

extension AppModel {
    /// Saves a record's notes as a `notes` version against the version the text was based on.
    /// Returns false when the notes were unchanged (no version). A newer version, from any
    /// change, refuses the save without writing.
    @discardableResult func saveNotes(recordID: String, notes: String, basedOn versionID: String) async throws -> Bool {
        guard canMutate, let repository else { throw SeqDeckError.message("SeqDeck is busy, so the notes were not saved yet. Your text is kept.") }
        guard !isScratchTab(recordID) else { throw SeqDeckError.message("Save this tab before adding notes.") }
        busy = true
        defer { busy = false }
        do {
            guard try await repository.setNotes(recordID: recordID, notes: notes, expectedCurrentVersionID: versionID) != nil else { return false }
        } catch {
            // If another writer moved the head, show what Revert will load and refresh Undo titles.
            if let current = try? await repository.record(id: recordID),
               let index = tabs.firstIndex(where: { $0.id == recordID }),
               tabs[index].versionID != current.versionID {
                let shown = tabs[index]
                tabs[index] = current
                canvasGeneration += 1
                clearImageExport(recordID: recordID)
                _ = rebindComparison(current)
                let dnaChanged = refreshAfterDNAChange(from: shown, to: current)
                await refresh(rescanSequence: dnaChanged)
            }
            await refreshAnnotationUndo()
            throw error
        }
        await noteContentOperation(recordID: recordID, name: "Edit Notes")
        message = notes.isEmpty ? "Notes cleared as a new version · Undo restores them" : "Notes saved as a new version · Undo restores the previous notes"
        return true
    }

    /// A full restore resets every window's notes drafts, so notes are read-only in every window
    /// from its preflight to its end. Restore refuses to start while any notes draft is unsaved.
    var notesLocked: Bool { library.restoring }

    /// Typing in the notes editor. A changed draft is kept by the window until saved or reverted.
    /// Returns false, changing nothing, while notes are locked.
    @discardableResult func editNotes(_ draft: RecordNotesDraft, recordID: String, text: String) -> Bool {
        guard !notesLocked else { return false }
        draft.text = text
        if draft.dirty {
            recordNotesDrafts[recordID] = draft
            if previewID == recordID { previewID = nil }
        }
        return true
    }
}

/// Session-owned so a failed save or a version conflict survives switching inspectors or tabs.
@MainActor final class RecordNotesDraft: ObservableObject {
    @Published var text: String
    @Published private(set) var saving = false
    @Published private(set) var failure: String?
    @Published private(set) var conflictingNotes = false
    private var baseNotes: String
    private(set) var baseVersion: String

    var dirty: Bool { text != baseNotes }

    init(record: DNARecord) {
        let stored = record.notes ?? ""
        text = stored
        baseNotes = stored
        baseVersion = record.versionID
    }

    func synchronize(with record: DNARecord) {
        guard record.versionID != baseVersion, !saving else { return }
        let stored = record.notes ?? ""
        if !dirty || text == stored {
            revert(to: record)
        } else if stored == baseNotes {
            baseVersion = record.versionID
            conflictingNotes = false
        } else {
            conflictingNotes = true
        }
    }

    func revert(to record: DNARecord) {
        baseNotes = record.notes ?? ""
        baseVersion = record.versionID
        text = baseNotes
        failure = nil
        conflictingNotes = false
    }

    func save(record: DNARecord, model: AppModel) {
        synchronize(with: record)
        guard dirty, !saving, !conflictingNotes, record.summary.deletedAt == nil else { return }
        let submitted = text, version = baseVersion, id = record.id
        saving = true
        failure = nil
        Task {
            do {
                _ = try await model.saveNotes(recordID: id, notes: submitted, basedOn: version)
                baseNotes = submitted
                if let current = model.tabs.first(where: { $0.id == id }), (current.notes ?? "") == submitted {
                    baseVersion = current.versionID
                }
            } catch {
                failure = error.localizedDescription
            }
            saving = false
            if let current = model.tabs.first(where: { $0.id == id }) { synchronize(with: current) }
        }
    }
}

/// The inspector saves notes on focus loss when the workspace is available, or with Save.
struct RecordNotesSection: View {
    @ObservedObject var model: AppModel
    let record: DNARecord
    @StateObject private var draft: RecordNotesDraft
    @FocusState private var focused: Bool

    init(model: AppModel, record: DNARecord) {
        self.model = model
        self.record = record
        let draft = model.recordNotesDrafts[record.id] ?? RecordNotesDraft(record: record)
        _draft = StateObject(wrappedValue: draft)
    }

    private var readOnly: Bool { record.summary.deletedAt != nil }
    private var canSave: Bool {
        !readOnly && model.canMutate && !model.importPresentationBlocked
            && model.dnaDraft?.isReviewing != true
            && model.comparisons[record.id]?.changes.applyReview == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("NOTES").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                if draft.dirty && !draft.saving { Circle().fill(Color.accentColor).frame(width: 6, height: 6).help("Edited, not saved yet") }
                Spacer()
                if draft.saving { ProgressView().controlSize(.mini) }
            }
            TextEditor(text: Binding(get: { draft.text }, set: { model.editNotes(draft, recordID: record.id, text: $0) }))
                .font(.system(size: 12))
                .focused($focused)
                .scrollContentBackground(.hidden)
                .padding(4)
                .frame(height: editorHeight)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(focused ? Color.accentColor.opacity(0.6) : Color(nsColor: .separatorColor)))
                .overlay(alignment: .topLeading) {
                    if draft.text.isEmpty && !focused {
                        Text(readOnly ? "No notes" : "Add notes…").font(.system(size: 12)).foregroundStyle(.tertiary)
                            .padding(.horizontal, 9).padding(.vertical, 4).allowsHitTesting(false)
                    }
                }
                .disabled(readOnly || model.notesLocked)
            footer
        }
        .onAppear { draft.synchronize(with: record) }
        .onChange(of: record.versionID) { _, _ in draft.synchronize(with: record) }
        .onChange(of: focused) { _, isFocused in if !isFocused { commit() } }
        .onDisappear { commit() }
    }

    @ViewBuilder private var footer: some View {
        if readOnly {
            Text("Records in Trash are read-only.").font(.caption).foregroundStyle(.secondary)
        } else if model.notesLocked {
            Text("Notes are read-only while the repository is restored.").font(.caption).foregroundStyle(.secondary)
        } else if draft.conflictingNotes || draft.failure != nil {
            Label(draft.conflictingNotes
                  ? "Saved notes changed. Copy your edits before choosing Revert to load the saved notes."
                  : draft.failure ?? "", systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
        if !readOnly && (draft.dirty || draft.failure != nil) && !draft.saving {
            HStack(spacing: 8) {
                Text("Saves when you click elsewhere").font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button("Revert") { draft.revert(to: record) }.help("Load the saved notes")
                Button("Save") { commit() }.disabled(!canSave || draft.conflictingNotes).help("Save the notes as a new version")
            }.controlSize(.small)
        }
    }

    private var editorHeight: CGFloat {
        let lines = draft.text.reduce(1) { $1 == "\n" ? $0 + 1 : $0 } + draft.text.count / 38
        return min(220, max(58, CGFloat(lines) * 16 + 12))
    }

    private func commit() {
        guard draft.dirty else { return }
        model.recordNotesDrafts[record.id] = draft
        guard canSave else { return }
        draft.save(record: model.tabs.first(where: { $0.id == record.id }) ?? record, model: model)
    }
}

/// Record History: the notes before and after a version.
struct NotesChangeView: View {
    let old: String?
    let new: String?
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            column("Before", old)
            column("After", new)
        }.padding(.top, 4)
    }
    private func column(_ title: String, _ text: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.uppercased()).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            Text(text ?? "No notes").font(.system(size: 12)).foregroundStyle(text == nil ? .tertiary : .primary)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .topLeading).padding(8)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 5))
        }.frame(maxWidth: .infinity, alignment: .topLeading)
    }

    static func summary(_ notes: (old: String?, new: String?)) -> String {
        switch (notes.old, notes.new) {
        case (nil, _?): return "Added"
        case (_?, nil): return "Removed"
        default: return "Changed"
        }
    }
}
