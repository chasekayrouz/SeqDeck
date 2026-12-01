#if DEBUG
import AppKit
import SeqDeckCore

extension AppModel {
    /// Exercises the actual AppKit menu and event dispatch, field editor and native undo manager.
    /// No second text history and no direct annotation Undo calls in this acceptance.
    func checkNativeUndo(recordID: String, output: URL) async throws {
        guard let repository, let window = NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil }) else { throw SeqDeckError.message("No acceptance window") }
        func require(_ value: Bool, _ message: String) throws { if !value { throw SeqDeckError.message(message) } }
        func menuItems(_ menu: NSMenu?) -> [NSMenuItem] { menu?.items.flatMap { [$0] + menuItems($0.submenu) } ?? [] }
        func undoItem(_ redo: Bool = false) throws -> NSMenuItem {
            if let edit = menuItems(NSApp.mainMenu).first(where: { $0.keyEquivalent.lowercased() == "z" })?.menu {
                edit.delegate?.menuNeedsUpdate?(edit);edit.update()
            }
            guard let item = menuItems(NSApp.mainMenu).first(where: { $0.keyEquivalent.lowercased() == "z" && $0.keyEquivalentModifierMask.contains(.shift) == redo }) else { throw SeqDeckError.message("No native Undo menu") }
            item.menu?.update()
            return item
        }
        func osEvent(_ commands: String) async throws {
            let process = Process();process.executableURL = URL(fileURLWithPath:"/usr/bin/osascript")
            process.arguments = ["-e", "tell application \"System Events\" to tell (first application process whose unix id is \(ProcessInfo.processInfo.processIdentifier))\nset frontmost to true\ndelay 0.1\n\(commands)\nend tell"]
            process.standardOutput = FileHandle.nullDevice
            try process.run();await Task.detached { process.waitUntilExit() }.value
            try require(process.terminationStatus == 0,"System Events delivery failed")
        }
        func menuUndo(_ redo: Bool = false) async throws {
            let item = try undoItem(redo)
            try require(item.isEnabled, "Expected enabled \(redo ? "Redo" : "Undo") menu item")
            try await osEvent("click menu item \"\(item.title)\" of menu \"Edit\" of menu bar item \"Edit\" of menu bar 1")
        }
        func key(_ character: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) async throws {
            let using = modifiers.contains(.command) ? (modifiers.contains(.shift) ? " using {command down, shift down}" : " using {command down}") : ""
            try await osEvent((code == 53 || code == 36) ? "key code \(code)" : "keystroke \"\(character.lowercased())\"\(using)")
        }

        func pause() async throws { try await Task.sleep(for: .milliseconds(150)) }
        func views(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(views) }
        func press(_ title: String, in sheet: NSWindow) async throws {
            sheet.makeKeyAndOrderFront(nil)
            try await key(title == "Cancel" ? "\u{1b}" : "\r", code: title == "Cancel" ? 53 : 36)
        }
        func focusWorkspace() throws {
            window.makeKeyAndOrderFront(nil)
            guard let root = window.contentView, let canvas = views(root).first(where: { $0 is NucleotideView }) else { throw SeqDeckError.message("No nucleotide canvas") }
            try require(window.makeFirstResponder(canvas), "Canvas cannot take keyboard focus")
        }
        let saved = try await repository.record(id: recordID)
        let history = try await repository.annotationUndoState(recordID: recordID)
        try focusWorkspace()
        for _ in 0..<30 where window.attachedSheet != nil { try await pause() }
        try focusWorkspace()
        try await pause()
        try await menuUndo();try await pause()
        try require(try await repository.record(id: recordID).features != saved.features, "Native menu did not Undo saved annotation")
        _ = try undoItem(true)
        try await key("Z", code: 6, modifiers: [.command,.shift]);try await pause()
        try require(try await repository.record(id: recordID).features == saved.features, "Keyboard did not Redo saved annotation")

        selectedFeatureID = saved.features.last!.id;editAnnotation();try await pause()
        guard let sheet = window.attachedSheet, let text = sheet.firstResponder as? NSTextView else { throw SeqDeckError.message("No native field editor") }
        let initial = text.string
        try require(!(try undoItem()).isEnabled, "Fresh draft unexpectedly offers saved annotation Undo")
        try await key("z", code: 6, modifiers: .command);try await pause()
        try require(try await repository.record(id: recordID).features == saved.features, "Empty text Undo fell through")
        text.setSelectedRange(NSRange(location: text.string.utf16.count, length: 0))
        try await key("x", code: 7);try await pause()
        try require(text.string == initial + "x", "Native typing failed")
        try await key("z", code: 6, modifiers: .command);try await pause()
        try require(text.string == initial, "Keyboard text Undo failed")
        try await key("Z", code: 6, modifiers: [.command,.shift]);try await pause()
        try require(text.string == initial + "x", "Keyboard text Redo failed")
        try await menuUndo();try await pause()
        try require(text.string == initial, "Edit-menu text Undo failed")
        try await menuUndo(true);try await pause()
        try require(text.string == initial + "x", "Edit-menu text Redo failed")

        // Focus another real form field. Native editors must not consume repository history.
        guard let root = sheet.contentView, let typeField = views(root).compactMap({ $0 as? NSTextField }).first(where: { $0.isEditable && $0.stringValue == "CDS" }) else { throw SeqDeckError.message("No type field") }
        sheet.makeFirstResponder(typeField);try await pause()
        guard let second = sheet.firstResponder as? NSTextView else { throw SeqDeckError.message("No second field editor") }
        let secondInitial = second.string
        second.setSelectedRange(NSRange(location: second.string.utf16.count,length: 0))
        try await key("x",code:7);try await pause();try await menuUndo();try await pause()
        try require(second.string == secondInitial, "Focus-change field Undo failed")
        try require(try await repository.record(id: recordID).features == saved.features, "Draft Undo mutated repository")
        let noteControl = views(root).first { view in
            if let field = view as? NSTextField { return field.isEditable && field.stringValue.hasPrefix("Synthetic") }
            if let text = view as? NSTextView { return text.isEditable && text.string.hasPrefix("Synthetic") }
            return false
        }
        guard let noteControl else { throw SeqDeckError.message("No multiline note control") }
        sheet.makeFirstResponder(noteControl);try await pause()
        guard let note = sheet.firstResponder as? NSTextView else { throw SeqDeckError.message("No note field editor") }
        let originalNote = note.string
        note.setSelectedRange(NSRange(location:note.string.utf16.count,length:0))
        try await key("x",code:7);try await pause()
        try await key("z",code:6,modifiers:.command);try await pause()
        try require(note.string == originalNote,"Multiline note keyboard Undo failed")
        try await menuUndo(true);try await pause()
        try require(note.string == originalNote + "x","Multiline note menu Redo failed")
        for theme in [AppAppearance.light,.dark] {
            appearance = theme;try await pause()
            try captureAnnotation(window,to:output.appendingPathComponent("Native-Undo-\(theme.rawValue).png"))
        }
        try await press("Cancel", in: sheet);try await pause()
        for _ in 0..<30 where window.attachedSheet != nil { try await pause() }
        try require(annotationEditor == nil, "Cancel did not dismiss form")
        try require(try await repository.record(id: recordID).features == saved.features, "Cancel persisted draft")
        try require(try await repository.annotationUndoState(recordID: recordID).undo == history.undo, "Cancel created history")

        editAnnotation();try await pause()
        guard let saveSheet = window.attachedSheet, let nameEditor = saveSheet.firstResponder as? NSTextView else { throw SeqDeckError.message("No save form") }
        nameEditor.setSelectedRange(NSRange(location:nameEditor.string.utf16.count,length:0))
        try await key("x",code:7);try await pause()
        try await press("Save", in: saveSheet);try await pause()
        for _ in 0..<30 where window.attachedSheet != nil || busy { try await pause() }
        try require(annotationEditor == nil, "Save did not dismiss form")
        try require(try await repository.record(id: recordID).features.last?.label == initial + "x", "Save did not persist typed label")
        try focusWorkspace()
        try await key("z",code:6,modifiers:.command);try await pause()
        try require(try await repository.record(id: recordID).features == saved.features, "Saved Undo after editor failed")
        try await menuUndo(true);try await pause()
        try require(try await repository.record(id: recordID).features.last?.label == initial + "x", "Saved Redo after editor failed")
        try await menuUndo();try await pause() // Return this acceptance's caller to its original snapshot.

        // Search is another native field; empty text history cannot target annotations.
        focusSearch(global: true);try await pause()
        if let frame = window.contentView?.superview,
           let searchField = views(frame).compactMap({ $0 as? NSTextField }).first(where: { $0.isEditable && ($0.placeholderString?.hasPrefix("Search") ?? false) }) {
            window.makeKeyAndOrderFront(nil);window.makeFirstResponder(searchField);try await pause()
        }
        guard let searchEditor = window.firstResponder as? NSTextView else { throw SeqDeckError.message("No search field editor") }
        let searchBefore = searchEditor.string
        searchEditor.setSelectedRange(NSRange(location:searchBefore.utf16.count,length:0))
        try await key("x",code:7);try await pause();try await key("z",code:6,modifiers:.command);try await pause()
        try require(searchEditor.string == searchBefore, "Search text Undo failed")
        try require(try await repository.record(id: recordID).features == saved.features, "Search text Undo mutated annotations")
        try focusWorkspace();search="";globalSearch=false

        if ProcessInfo.processInfo.environment["SEQDECK_NATIVE_KEYBOARD"] == "1" {
            // Drive the real native Rename sheet and inspect its native field editor.
            let driver = Process();driver.executableURL = URL(fileURLWithPath:"/usr/bin/osascript")
            driver.standardOutput = FileHandle.nullDevice
            driver.arguments = ["-e", """
            tell application "System Events" to tell (first application process whose unix id is \(ProcessInfo.processInfo.processIdentifier))
                try
                    set frontmost to true
                    click menu item "Rename Selected Sequence…" of menu "Repository" of menu bar item "Repository" of menu bar 1
                    delay 0.5
                    keystroke "a" using command down
                    keystroke "x"
                    delay 0.4
                    keystroke "z" using command down
                    delay 0.4
                    keystroke "z" using {command down, shift down}
                    delay 0.4
                    key code 53
                on error explanation number codeNumber
                    key code 53
                    error explanation number codeNumber
                end try
            end tell
            """]
            var seen = [String]()
            let observer = Timer(timeInterval:0.03,repeats:true) { _ in
                MainActor.assumeIsolated {
                    if let editor = (NSApp.modalWindow ?? NSApp.keyWindow)?.firstResponder as? NSTextView, seen.last != editor.string {
                        seen.append(editor.string)
                    }
                }
            }
            await refresh();try await pause()
            selection = [recordID];try await pause()
            try require(selection == [recordID],"Rename acceptance lost selected record")
            if let menu = menuItems(NSApp.mainMenu).first(where: { $0.title == "Rename Selected Sequence…" })?.menu {
                menu.delegate?.menuNeedsUpdate?(menu);menu.update()
            }
            RunLoop.main.add(observer,forMode:.common)
            RunLoop.main.add(observer,forMode:.modalPanel)
            try driver.run()
            await Task.detached { driver.waitUntilExit() }.value
            observer.invalidate()
            for _ in 0..<30 where window.attachedSheet != nil { try await pause() }
            try require(driver.terminationStatus == 0,"Native Rename Undo/Redo acceptance failed")
            try require(seen == [saved.summary.name,"x",saved.summary.name,"x"],"Native Rename editor values: \(seen)")
            try require(try await repository.record(id:recordID).summary.name == saved.summary.name,"Cancelled rename changed stored name")
            try require(try await repository.record(id:recordID).features == saved.features,"Rename text Undo changed annotations")
            print("PASS native Rename: typing, Cmd-Z, Shift-Cmd-Z, Escape, unchanged record/annotations")
        }

        // Second tab has no annotation history: commands must not reach the first record.
        let otherFile = databaseURL.deletingLastPathComponent().appendingPathComponent("undo-other.fasta")
        try Data(">Other native Undo record\nATGAAA\n".utf8).write(to:otherFile)
        let otherID = try await repository.importSequences(urls:[otherFile],folderID:nil)[0]
        await open(otherID);try focusWorkspace();try await pause()
        try require(!(try undoItem()).isEnabled && !(try undoItem(true)).isEnabled, "Other tab inherited Undo/Redo")
        try await key("z",code:6,modifiers:.command);try await pause()
        try require(try await repository.record(id:recordID).features == saved.features,"Other tab Undo mutated first record")
        activeID=recordID;try await pause()
        try require((try undoItem()).isEnabled, "Returning tab did not restore Undo enablement")
        print("PASS native Undo: typing, empty-history isolation, Cmd-Z/Shift-Cmd-Z and Edit menu, field focus, Save/Cancel, search, saved Undo/Redo, tab isolation")
    }
}
#endif
