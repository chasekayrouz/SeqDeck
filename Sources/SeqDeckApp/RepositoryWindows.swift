import AppKit
import SwiftUI
import SeqDeckCore

/// Owns the main-window list, including saved workspaces whose scenes are still mounting.
@MainActor final class RepositoryWindows: ObservableObject {
    static let primaryScene = "repository"
    static let scene = "repository-window"
    static let primaryID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    let library: LibrarySession
    private(set) var primary: AppModel
    private var entries: [(id: UUID, model: AppModel)]
    private var restored = false
    private var lastSaved: WorkspaceList?
    /// A window closed since the list was last saved, such as while the library was opening.
    private var closedWindowUnsaved = false
    private var handlingTermination = false
    private var pendingFiles: [[URL]] = []
    private var windowDelegates: [UUID: CloseDelegate] = [:]
    @Published private var lastAnnouncedFocusID: UUID?

    init(library: LibrarySession) {
        self.library = library
        let saved = WorkspaceList.load(from: library.workspaceURL).windows
        primary = AppModel(library: library, workspace: saved[0])
        entries = [(Self.primaryID, primary)]
        for state in saved.dropFirst() { entries.append((UUID(), AppModel(library: library, workspace: state))) }
        library.windows = self
    }

    func model(for id: UUID) -> AppModel? { entries.first { $0.id == id }?.model }
    var focusedModel: AppModel? { commandModel(for: NSApp?.keyWindow) }
    var settingsModel: AppModel { entries.first?.model ?? primary }

    /// Closing the primary window can leave other workspaces open. Opening its
    /// singleton scene again starts a new workspace without restoring closed tabs.
    func presentPrimaryWorkspace() -> AppModel {
        if let existing = model(for: Self.primaryID) { return existing }
        primary = AppModel(library: library)
        entries.append((Self.primaryID, primary))
        return primary
    }

    func prepareWindow(recordID: String? = nil) -> UUID {
        let id = UUID()
        let workspace = WorkspaceState(tabIDs: recordID.map { [$0] } ?? [], activeID: recordID)
        entries.append((id, AppModel(library: library, workspace: workspace)))
        return id
    }

    func restoreRemaining(using open: (UUID) -> Void) {
        guard !restored else { return }
        restored = true
        for entry in entries.dropFirst() where entry.model.nativeWindow == nil { open(entry.id) }
    }

    func saveWorkspaces() throws {
        guard library.repository != nil, !library.terminating else { return }
        try writeWorkspaces()
    }

    /// An approved close is not quit teardown: it leaves the saved list even while Quit waits
    /// for the library to open. Until the library has opened, the sidecar is evidence of a
    /// library (`LibrarySession.open`), so nothing is written before then.
    func saveClosedWindows() {
        guard closedWindowUnsaved, library.repository != nil else { return }
        do { try writeWorkspaces() } catch { entries.first?.model.error = error.localizedDescription }
    }

    private func writeWorkspaces() throws {
        // A slow-starting scene still contributes its saved IDs.
        let states = entries.map { $0.model.workspaceReady ? $0.model.workspaceState : $0.model.initialWorkspace }
        let workspace = WorkspaceList(windows: states)
        if workspace != lastSaved {
            try workspace.save(to: library.workspaceURL)
            lastSaved = workspace
        }
        closedWindowUnsaved = false
    }

    /// Only a registered main window or its sheet is a repository command target.
    func commandModel(for key: NSWindow?) -> AppModel? {
        guard let window = key?.sheetParent ?? key else { return nil }
        return entries.first { $0.model.nativeWindow === window }?.model
    }

    func refreshCommandFocus() {
        // Notifications invalidate the menu. Resolve its target from AppKit after
        // the transition, including when a transient panel has already resigned.
        let current = focusedModel
        let id = entries.first { $0.model === current }?.id
        if lastAnnouncedFocusID != id { lastAnnouncedFocusID = id }
        flushPendingFiles()
    }

    func openFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        pendingFiles.append(urls)
        flushPendingFiles()
    }

    func flushPendingFiles() {
        guard !pendingFiles.isEmpty, !library.restoring, !library.terminating,
              let target = focusedModel ?? entries.first(where: { $0.model.nativeWindow != nil })?.model,
              target.workspaceReady, !target.closingWindow else { return }
        let batches = pendingFiles
        pendingFiles = []
        for urls in batches { target.openExternal(urls) }
    }

    func bind(_ window: NSWindow, id: UUID) {
        guard let model = model(for: id), model.nativeWindow !== window else { return }
        model.nativeWindow = window
        window.isRestorable = false // The library sidecar owns restoration.
        window.tabbingMode = .disallowed
        let delegate = CloseDelegate(windows: self, id: id, forwarding: window.delegate)
        windowDelegates[id] = delegate
        window.delegate = delegate
        refreshCommandFocus()
    }

    func shouldClose(_ id: UUID) -> Bool {
        guard let model = model(for: id) else { return true }
        if library.restoring || library.quitBackupRunning || library.terminating || handlingTermination { return false }
        if entries.count == 1 {
            // Keep the last window available if the user cancels Quit or wants to save.
            // Quit from the run loop, not a main-actor job: AppKit waits inside `terminate`
            // for the quit backup's reply, which main-actor tasks send.
            NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
            return false
        }
        let issues = WindowLifecycleIssues([model])
        if issues.working || issues.hasSheet {
            model.message = "Finish or cancel the work in this window before closing it."
            return false
        }
        model.closingWindow = true
        let approved = confirmUnsaved(issues, quitting: false)
        if !approved { model.closingWindow = false }
        return approved
    }

    func didClose(_ id: UUID) {
        guard let model = model(for: id) else { return }
        model.releaseClosedWindow()
        model.nativeWindow = nil
        library.unregister(model)
        objectWillChange.send()
        entries.removeAll { $0.id == id }
        windowDelegates[id] = nil
        refreshCommandFocus()
        closedWindowUnsaved = true
        saveClosedWindows()
    }

    func terminationReply(replyAfterStartup: @escaping @MainActor (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }) -> NSApplication.TerminateReply {
        guard !handlingTermination, !library.terminating, !library.quitBackupRunning, !library.restoring else { return .terminateCancel }
        if let openTask = library.openTask {
            // Finish the non-cancellable open/migration before replying to AppKit.
            library.terminating = true
            library.notify()
            Task {
                await openTask.value
                if primary.beginQuitBackup(reply: replyAfterStartup) == .terminateNow {
                    replyAfterStartup(true)
                }
            }
            return .terminateLater
        }
        handlingTermination = true
        defer { handlingTermination = false }
        library.terminating = true
        var willTerminate = false
        defer { if !willTerminate { library.terminating = false; library.notify() } }
        let models = entries.map(\.model)
        let issues = WindowLifecycleIssues(models)
        if AppModel.isHarnessRun {
            willTerminate = !issues.working
            return willTerminate ? .terminateNow : .terminateCancel
        }
        guard NSApp?.isRunning == true else {
            return issues.working || issues.hasSheet || issues.hasUnsaved ? .terminateCancel : .terminateNow
        }
        if issues.hasSheet {
            let alert = NSAlert()
            alert.messageText = "Finish open dialogs before quitting"
            alert.informativeText = "Save or cancel the open dialogs in your SeqDeck windows, then quit again."
            alert.addButton(withTitle: "Keep Working")
            alert.runModal()
            issues.firstSheet?.nativeWindow?.makeKeyAndOrderFront(nil)
            return .terminateCancel
        }
        if issues.working {
            let alert = NSAlert()
            alert.messageText = "SeqDeck is still working"
            alert.informativeText = "An import, export or library change is in progress. Quitting now can leave an export incomplete and skips the quit backup."
            alert.addButton(withTitle: "Keep Working")
            alert.addButton(withTitle: "Quit Anyway")
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        }
        guard confirmUnsaved(issues, quitting: true) else { return .terminateCancel }
        // The state is normally saved as each window changes. Avoid writes during quit teardown.
        let reply = issues.working ? NSApplication.TerminateReply.terminateNow
            : (models.first?.beginQuitBackup() ?? .terminateNow)
        willTerminate = reply != .terminateCancel
        return reply
    }

    private func confirmUnsaved(_ issues: WindowLifecycleIssues, quitting: Bool) -> Bool {
        guard issues.hasUnsaved else { return true }
        guard NSApp?.isRunning == true else { return false }
        let alert = NSAlert()
        alert.messageText = quitting ? "Quit with unsaved work?" : "Close this window with unsaved work?"
        var details: [String] = []
        if issues.drafts > 0 { details.append(issues.drafts == 1 ? "1 DNA draft" : "\(issues.drafts) DNA drafts") }
        if issues.notes > 0 { details.append(issues.notes == 1 ? "1 notes draft" : "\(issues.notes) notes drafts") }
        if issues.scratchTabs > 0 { details.append(issues.scratchTabs == 1 ? "1 scratch tab" : "\(issues.scratchTabs) scratch tabs") }
        alert.informativeText = "Unsaved work: " + details.joined(separator: ", ") + ". Review it to save before continuing."
        alert.addButton(withTitle: "Review Work")
        alert.addButton(withTitle: quitting ? "Discard and Quit" : "Discard and Close")
        alert.buttons[1].hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if let model = issues.firstUnsaved {
                model.nativeWindow?.makeKeyAndOrderFront(nil)
                if model.dnaDraft?.hasChanges != true,
                   let tab = model.tabs.first(where: { model.recordNotesDrafts[$0.id]?.dirty == true || model.isScratchTab($0.id) }) {
                    model.activeID = tab.id
                    if model.recordNotesDrafts[tab.id]?.dirty == true { model.inspectorVisible = true }
                }
            }
            return false
        case .alertSecondButtonReturn: return true
        default: return false
        }
    }
}

@MainActor struct WindowLifecycleIssues {
    let firstUnsaved: AppModel?
    let firstSheet: AppModel?
    let drafts: Int
    let scratchTabs: Int
    let notes: Int
    let working: Bool
    var hasUnsaved: Bool { drafts > 0 || scratchTabs > 0 || notes > 0 }
    var hasSheet: Bool { firstSheet != nil }

    init(_ models: [AppModel]) {
        let drafted = models.filter { $0.dnaDraft?.hasChanges == true }
        drafts = drafted.count
        scratchTabs = models.reduce(0) { $0 + $1.scratchTabs.count }
        notes = models.reduce(0) { $0 + $1.recordNotesDrafts.values.filter(\.dirty).count }
        firstUnsaved = drafted.first ?? models.first { $0.recordNotesDrafts.values.contains(where: \.dirty) || !$0.scratchTabs.isEmpty }
        firstSheet = models.first { $0.nativeWindow?.attachedSheet != nil || $0.typingSheetRequested }
        working = models.contains { $0.hasUnfinishedLibraryWork || $0.recordNotesDrafts.values.contains(where: \.saving) || $0.scratchTabs.values.contains(where: \.saving) }
    }
}

/// Keep SwiftUI's native delegate methods for scene bookkeeping, toolbar and sizing.
@MainActor private final class CloseDelegate: NSObject, NSWindowDelegate {
    weak var windows: RepositoryWindows?
    let id: UUID
    weak var original: (any NSWindowDelegate)?

    init(windows: RepositoryWindows, id: UUID, forwarding original: (any NSWindowDelegate)?) {
        self.windows = windows
        self.id = id
        self.original = original
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard windows?.shouldClose(id) ?? true else { return false }
        approvedClose = original?.windowShouldClose?(sender) ?? true
        if !approvedClose { windows?.model(for: id)?.closingWindow = false }
        return approvedClose
    }

    func windowWillClose(_ notification: Notification) {
        original?.windowWillClose?(notification)
        // AppKit can send close notifications while tearing down after Quit.
        // Only an approved close button action changes the saved window list.
        if approvedClose { windows?.didClose(id) }
    }

    private var approvedClose = false

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || original?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        if original?.responds(to: selector) == true { return original }
        return super.forwardingTarget(for: selector)
    }
}

/// File opens and normal launches converge on one primary scene.
struct PrimaryRepositoryScene: View {
    let windows: RepositoryWindows
    @State private var model: AppModel?

    var body: some View {
        Group {
            if let model {
                RepositoryWindowView(model: model, windows: windows, id: RepositoryWindows.primaryID)
            } else {
                Color.clear
            }
        }
        .onAppear { model = windows.presentPrimaryWorkspace() }
    }
}

struct RepositoryWindowView: View {
    @ObservedObject var model: AppModel
    let windows: RepositoryWindows
    let id: UUID
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ContentView(model: model)
            .task { await model.start() }
            .background(WindowProbe { windows.bind($0, id: id) })
            .onAppear {
                NSApp.appearance = model.appearance.native
                if id == RepositoryWindows.primaryID {
                    windows.restoreRemaining { openWindow(id: RepositoryWindows.scene, value: $0) }
                }
            }
            .preferredColorScheme(model.appearance == .system ? nil : (model.appearance == .dark ? .dark : .light))
            .frame(minWidth: 980, minHeight: 620)
    }
}

private struct WindowProbe: NSViewRepresentable {
    let didMount: (NSWindow) -> Void
    func makeNSView(context: Context) -> Probe {
        let view = Probe()
        view.didMount = didMount
        return view
    }
    func updateNSView(_ view: Probe, context: Context) { view.didMount = didMount }

    final class Probe: NSView {
        var didMount: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            // SwiftUI finishes setting up its window delegate during mounting.
            DispatchQueue.main.async { [weak self, weak window] in
                guard let window, self?.window === window else { return }
                self?.didMount?(window)
            }
        }
    }
}
