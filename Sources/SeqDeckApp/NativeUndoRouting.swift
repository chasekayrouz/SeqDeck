import AppKit
import Combine

/// Only routes the existing Edit commands. NSTextView's native UndoManager owns all
/// draft text history; Repository continues to own saved annotation history, and the
/// model's library journal competes with it by recency.
@MainActor final class NativeUndoRouting: ObservableObject {
    struct Focus: Equatable {
        var text = false
        var undo = false
        var redo = false
        var undoTitle = "Undo"
        var redoTitle = "Redo"
        var blocksAnnotations = true
    }
    @Published private var focus = Focus()
    /// Bumped when the Edit DNA draft's Undo state changes, so the Edit menu refreshes.
    @Published private var draftUndoTick = 0

    init() {
        // Window updates include responder changes between controls. Compare snapshots
        // before publishing, so menu rendering cannot create a notification loop.
        for notification in [NSWindow.didUpdateNotification, NSWindow.didBecomeKeyNotification,
                             NSWindow.didResignKeyNotification, NSApplication.didUpdateNotification, NSText.didBeginEditingNotification,
                             NSText.didEndEditingNotification, NSText.didChangeNotification,
                             .NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange,
                             .NSUndoManagerDidCloseUndoGroup] {
            NotificationCenter.default.addObserver(self, selector: #selector(focusChanged), name: notification, object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(draftUndoChanged), name: .dnaDraftUndoChanged, object: nil)
    }
    @objc private func draftUndoChanged(_ notification: Notification) { draftUndoTick &+= 1 }
    deinit { NotificationCenter.default.removeObserver(self) }
    @objc private func focusChanged(_ notification: Notification) {
        // Field editor/UndoManager notifications can arrive before the native state settles.
        // AppKit dialogs may run a nested modal loop: dispatch-queue work alone
        // can wait until the dialog closes, leaving keyboard enablement stale.
        RunLoop.main.perform(inModes: [.default, .modalPanel, .eventTracking]) { [weak self] in MainActor.assumeIsolated { self?.refresh() } }
    }
    private func readFocus() -> Focus {
        var value = Focus()
        guard let window = NSApp.keyWindow else { return value }
        value.blocksAnnotations = window is NSPanel || NSApp.modalWindow != nil || window.sheetParent != nil || window.attachedSheet != nil
        if let text = window.firstResponder as? NSTextView {
            value.text = true
            value.undo = text.undoManager?.canUndo == true
            value.redo = text.undoManager?.canRedo == true
            value.undoTitle = text.undoManager?.undoMenuItemTitle ?? "Undo"
            value.redoTitle = text.undoManager?.redoMenuItemTitle ?? "Redo"
        }
        return value
    }
    private func refresh() {
        let current = readFocus()
        if current != focus { focus = current }
    }
    func enabled(model: AppModel, redo: Bool) -> Bool {
        if focus.text { return redo ? focus.redo : focus.undo }
        // While Edit DNA is open, ⌘Z undoes the last draft edit.
        if let draft = model.activeDNADraft { return !focus.blocksAnnotations && model.canMutate && (redo ? draft.canRedo : draft.canUndo) }
        return !focus.blocksAnnotations && model.annotationEditor == nil && model.canMutate
            && (model.activeIsScratch ? model.scratchUndoName(redo: redo) != nil : model.undoTarget(redo: redo) != nil)
    }
    func title(model: AppModel, redo: Bool) -> String {
        if focus.text { return redo ? focus.redoTitle : focus.undoTitle }
        if focus.blocksAnnotations { return redo ? "Redo" : "Undo" }
        if let draft = model.activeDNADraft { return draft.undoTitle(redo: redo) }
        if model.activeIsScratch {
            return (redo ? "Redo" : "Undo") + (model.scratchUndoName(redo: redo).map { " " + $0 } ?? "")
        }
        return model.undoMenuTitle(redo: redo)
    }
    func perform(model: AppModel, redo: Bool) {
        if let window = model.nativeWindow, (NSApp.keyWindow?.sheetParent ?? NSApp.keyWindow) !== window { return }
        // Re-read the actual responder at dispatch, never route from cached menu state.
        if let text = NSApp.keyWindow?.firstResponder as? NSTextView {
            let manager = text.undoManager
            if redo { if manager?.canRedo == true { manager?.redo() } }
            else { if manager?.canUndo == true { manager?.undo() } }
            refresh()
            return // Empty text history must NEVER fall through to saved annotations.
        }
        // An Edit DNA draft's history must never fall through to saved versions either.
        if let draft = model.activeDNADraft {
            guard !readFocus().blocksAnnotations, model.canMutate else { return }
            if redo { draft.redo() } else { draft.undo() }
            return
        }
        guard !readFocus().blocksAnnotations, model.annotationEditor == nil, model.canMutate else { return }
        if model.activeIsScratch {
            model.undoScratchEdit(redo: redo)
            return
        }
        switch model.undoTarget(redo: redo) {
        case .annotation?:
            guard let record = model.active else { return }
            Task {
                guard model.activeID == record.id, model.active?.versionID == record.versionID else { return }
                await model.undoAnnotation(redo: redo)
            }
        case .library(let change)?: Task { await model.applyLibraryUndo(change, redo: redo) }
        case nil: break
        }
    }
}
