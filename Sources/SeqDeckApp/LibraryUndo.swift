import AppKit
import SeqDeckCore

/// Library Undo/Redo (session only). Each action records its before/after placements;
/// Undo and Redo re-apply them through `applyPlacements`, which changes nothing unless
/// the library still matches. ⌘Z follows whichever of this journal and the active
/// record's annotation history acted last; focused text fields keep native Undo.
extension AppModel {
    // MARK: Journaled actions (run inside metadataMutation or changeTrash)

    func journalRename(id: String, name: String, expectedCurrentVersionID: String?, in repository: Repository) async throws {
        let before = try await repository.recordPlacements(ids: [id])
        // The repository rename keeps the sheet's stale-version check and exact no-op rule.
        try await repository.renameRecord(id: id, name: name, expectedCurrentVersionID: expectedCurrentVersionID)
        let after = try await repository.recordPlacements(ids: [id])
        if after != before { libraryUndo.record(LibraryChange(name: LibraryChange.renameTitle(1), before: before, after: after)) }
    }

    func journalMove(ids: [String], to folderID: String?, in repository: Repository) async throws {
        // A Scratchpad record moved anywhere (the root included) leaves the Scratchpad.
        let before = try await repository.recordPlacements(ids: Self.distinct(ids)).filter { $0.folderID != folderID || $0.scratch }
        guard !before.isEmpty else { return }
        let after = before.map { placement in var moved = placement; moved.folderID = folderID; moved.scratch = false; return moved }
        try await repository.applyPlacements(after, expecting: before)
        libraryUndo.record(LibraryChange(name: LibraryChange.moveTitle(after.count), before: before, after: after))
    }

    func journalTrash(ids: [String], restore: Bool, in repository: Repository) async throws {
        let before = try await repository.recordPlacements(ids: Self.distinct(ids)).filter { $0.trashed == restore }
        guard !before.isEmpty else { return }
        let after = before.map { placement in var changed = placement; changed.trashed = !restore; return changed }
        try await repository.applyPlacements(after, expecting: before)
        libraryUndo.record(LibraryChange(name: restore ? LibraryChange.restoreTitle : LibraryChange.trashTitle, before: before, after: after))
    }

    /// Renames or moves one folder; `parentID: .some(nil)` moves it to the root.
    func journalFolder(id: String, name: String? = nil, parentID: String?? = nil, in repository: Repository) async throws {
        let before = try await repository.folderPlacement(id: id)
        var target = before
        if let name { target.name = name }
        if let parentID { target.parentID = parentID }
        guard target != before else { return }
        try await repository.applyPlacements([], expecting: [], folder: target, expectingFolder: before)
        let after = try await repository.folderPlacement(id: id)
        guard after != before else { return }
        libraryUndo.record(LibraryChange(name: name == nil ? LibraryChange.moveFolderTitle : LibraryChange.renameFolderTitle, folderBefore: before, folderAfter: after))
    }

    /// New Folder with Selection: Undo moves the records back and leaves the new folder.
    func journalNewFolder(name: String, parentID: String?, moving ids: [String], in repository: Repository) async throws -> String {
        let before = try await repository.recordPlacements(ids: Self.distinct(ids))
        let folder = try await repository.createFolder(name: name, parentID: parentID, moving: ids)
        let after = before.map { placement in var moved = placement; moved.folderID = folder; moved.scratch = false; return moved }
        libraryUndo.record(LibraryChange(name: LibraryChange.moveTitle(after.count), before: before, after: after))
        return folder
    }

    nonisolated static func distinct(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }

    // MARK: Edit menu

    /// What ⌘Z (or ⇧⌘Z) acts on when no text field owns it.
    func undoTarget(redo: Bool) -> LibraryUndoJournal.Target? {
        let available = !activeIsScratch && active?.summary.deletedAt == nil && (redo ? annotationUndo?.redo : annotationUndo?.undo) != nil
        return libraryUndo.target(redo: redo, activeRecordID: activeID, annotationAvailable: available)
    }

    func undoMenuTitle(redo: Bool) -> String {
        let verb = redo ? "Redo" : "Undo"
        switch undoTarget(redo: redo) {
        case .annotation?: return verb + ((redo ? annotationUndo?.redo : annotationUndo?.undo).map { " " + $0 } ?? "")
        case .library(let change)?: return verb + " " + change.name
        case nil: return verb
        }
    }

    /// Re-applies a journaled change. A refusal (the library changed since) changes
    /// nothing, explains why and drops the entry.
    func applyLibraryUndo(_ change: LibraryChange, redo: Bool) async {
        let target = redo ? change.after : change.before, expected = redo ? change.before : change.after
        let folder = redo ? change.folderAfter : change.folderBefore, expectedFolder = redo ? change.folderBefore : change.folderAfter
        let trashChanged = zip(change.before, change.after).filter { $0.trashed != $1.trashed }.map(\.0.id)
        let verb = redo ? "Redo" : "Undo"
        guard !library.draftBlocksTrash(trashChanged, from: self) else { return }
        await metadataMutation(ids: folder == nil ? Set(target.map(\.id)) : nil) { repository in
            do { try await repository.applyPlacements(target, expecting: expected, folder: folder, expectingFolder: expectedFolder) }
            catch {
                libraryUndo.drop(change, redo: redo)
                let reason = redo ? error.localizedDescription.replacingOccurrences(of: "not undone", with: "not redone") : error.localizedDescription
                throw SeqDeckError.message("“\(verb) \(change.name)” was refused and removed from \(verb). \(reason)")
            }
            libraryUndo.complete(change, redo: redo)
            // Trash changes end those records' tabs and annotation history, as Move to Trash does.
            for id in trashChanged { close(id) }
            message = "\(redo ? "Redid" : "Undid") \(change.name)"
        }
    }
}
