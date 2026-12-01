import AppKit
import SeqDeckCore

extension AppModel {
    func promptRenameRecord(_ id: String) {
        guard canMutate, let record = records.first(where: { $0.id == id }) ?? tabs.first(where: { $0.id == id })?.summary else { return }
        promptName(title: "Rename Sequence", value: record.name) { [weak self] name in
            guard let name else { return }
            Task { await self?.renameRecord(id: id, name: name, expectedCurrentVersionID: record.currentVersionID) }
        }
    }

    func promptRenameFolder(_ id: String) {
        guard canMutate, let folder = folders.first(where: { $0.id == id }) else { return }
        promptName(title: "Rename Folder", value: folder.name) { [weak self] name in
            guard let name else { return }
            Task { await self?.renameFolder(id: id, name: name) }
        }
    }

    private func promptName(title: String, value: String, completion: @escaping (String?) -> Void) {
        guard let parent = nativeWindow ?? NSApp.keyWindow, parent.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(string: value)
        field.frame = NSRect(x: 0, y: 0, width: 330, height: 24)
        alert.accessoryView = field
        // AppKit field editors default to no undo unless explicitly enabled.
        (alert.window.fieldEditor(true, for: field) as? NSTextView)?.allowsUndo = true
        alert.window.initialFirstResponder = field
        field.selectText(nil)
        // A sheet keeps the native text responder and app Edit commands active. A
        // synchronous app-modal loop disables SwiftUI command callbacks (including Undo).
        alert.beginSheetModal(for: parent) { response in
            completion(response == .alertFirstButtonReturn ? field.stringValue : nil)
        }
    }

    func promptDeleteFolder(_ id: String) {
        guard canMutate, let folder = folders.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = "Delete folder ‘\(folder.name)’?"
        alert.informativeText = "Only empty folders can be deleted. Sequences and subfolders will never be deleted by this action."
        alert.addButton(withTitle: "Delete Empty Folder")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn { Task { await deleteFolder(id: id) } }
    }

    func promptTrash(_ ids: [String]) {
        guard canMutate, !ids.isEmpty else { return }
        if inTrash { Task { await changeTrash(ids: ids, restore: true) }; return }
        let alert = NSAlert()
        alert.messageText = "Move \(ids.count) sequence\(ids.count == 1 ? "" : "s") to Trash?"
        alert.informativeText = "You can restore them to their original folders from Trash. Stored DNA is preserved."
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn { Task { await changeTrash(ids: ids, restore: false) } }
    }

    func promptBackup() {
        guard canMutate else { return }
        do { try FileManager.default.createDirectory(at: backupDirectory, withIntermediateDirectories: true) }
        catch { self.error = error.localizedDescription; return }
        let panel = NSSavePanel()
        panel.title = "Back Up Repository"
        panel.nameFieldStringValue = Repository.backupFilename()
        panel.directoryURL = backupDirectory
        panel.message = "A complete SQLite snapshot, including original imports and Trash. Choose a new filename; existing files are never overwritten."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { if let backup = await backUp(to: url) { NSWorkspace.shared.activateFileViewerSelecting([backup]) } }
    }

    func showBackups() {
        do {
            try FileManager.default.createDirectory(at: backupDirectory, withIntermediateDirectories: true)
            NSWorkspace.shared.open(backupDirectory)
        } catch { self.error = error.localizedDescription }
    }

    func promptRestore() {
        guard !busy, !library.restoring, !library.terminating, recoveryError != nil || canMutate else { return }
        let panel = NSOpenPanel()
        panel.title = "Restore Repository from Backup"
        panel.directoryURL = backupDirectory
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let alert = NSAlert()
        alert.messageText = "Restore the repository from ‘\(url.lastPathComponent)’?"
        alert.informativeText = repository == nil
            ? "SeqDeck will validate the backup before recovery and preserve any readable damaged database files first."
            : "This replaces the current library, including Trash. SeqDeck will validate the backup and save a safety copy of your current repository first. Open tabs will reload from the restored library."
        alert.addButton(withTitle: "Restore Repository")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            Task { if repository == nil { await recoverFromBackup(url) } else { await restoreBackup(from: url) } }
        }
    }

    func promptFASTAExport(_ ids: [String]) {
        guard repository != nil, !ids.isEmpty, exportAllowed("Export FASTA") else { return }
        let selected = Set(ids)
        let orderedIDs = records.filter { selected.contains($0.id) }.map(\.id)
        guard !orderedIDs.isEmpty else { return }
        let panel = NSSavePanel()
        panel.title = "Export FASTA"
        panel.nameFieldStringValue = orderedIDs.count == 1
            ? (records.first { $0.id == orderedIDs[0] }?.name ?? "sequence") + ".fasta" : "SeqDeck-sequences.fasta"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await exportFASTA(orderedIDs, to: url) }
    }

    func promptOriginalExport(_ id: String) {
        guard let repository, exportAllowed("Export Original Source") else { return }
        Task {
            do {
                let source = try await repository.originalSource(recordID: id)
                guard exportAllowed("Export Original Source") else { return }
                let panel = NSSavePanel()
                panel.title = "Export Original Source"
                panel.nameFieldStringValue = source.filename
                guard panel.runModal() == .OK, let url = panel.url else { return }
                await exportOriginal(id, to: url)
            } catch { self.error = error.localizedDescription }
        }
    }
}
