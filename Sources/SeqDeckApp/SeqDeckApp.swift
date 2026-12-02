import SwiftUI
import AppKit
import SeqDeckCore

/// Resolve the library identity, then lock it before SwiftUI creates any session.
@main enum SeqDeckLauncher {
    static let location = LibraryLocation.resolve(
        bundleIdentifier: Bundle.main.bundleIdentifier,
        environment: ProcessInfo.processInfo.environment,
        arguments: CommandLine.arguments,
        override: nil,
        applicationSupport: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0],
        accountApplicationSupport: accountApplicationSupport)
    /// The account's own Application Support folder from the user database, which
    /// `CFFIXED_USER_HOME` does not redirect, so a redirected launch still can't name a user library.
    private static var accountApplicationSupport: URL? {
        guard let entry = getpwuid(getuid()), let home = entry.pointee.pw_dir else { return nil }
        return URL(fileURLWithPath: String(cString: home), isDirectory: true)
            .appendingPathComponent("Library/Application Support", isDirectory: true)
    }
    /// Harness behaviour follows the resolved launch, not the raw arguments.
    static let isHarnessRun = (try? location.get())?.isSmokeTest == true

    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development build"

    struct LaunchRefusal: Error {
        let title: String
        let reason: String
    }

    static let prepared = prepareLibrary(location, version: version)

    @MainActor static func main() {
        if case .failure(let refusal) = prepared { refuse(refusal.title, refusal.reason) }
        SeqDeckApp.main()
    }

    /// The entire pre-scene decision. The modal is only presentation of its refusal.
    static func prepareLibrary(_ location: Result<LibraryLocation, LibraryRefusal>, version: String) -> Result<LibraryLock.Held, LaunchRefusal> {
        switch location {
        case .failure(let refusal):
            return .failure(LaunchRefusal(title: "SeqDeck can’t tell which library to open", reason: refusal.reason + "\n\n" + LibraryRefusal.guidance))
        case .success(let library):
            do { return .success(try LibraryLock.acquire(for: library.databaseURL, version: version)) }
            catch LibraryLock.Failure.occupied(let holder, let pid) {
                return .failure(LaunchRefusal(title: "This library is already open.", reason: LibraryLock.Failure.occupied(version: holder, pid: pid).localizedDescription))
            } catch { return .failure(LaunchRefusal(title: "SeqDeck could not lock this library.", reason: error.localizedDescription)) }
        }
    }

    /// Complete AppKit launch so the pre-scene alert can answer accessibility requests.
    @MainActor private static func refuse(_ title: String, _ reason: String) -> Never {
        FileHandle.standardError.write(Data("SeqDeck: \(reason)\n".utf8))
        let application = NSApplication.shared
        application.setActivationPolicy(.regular)
        application.finishLaunching()
        application.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = title
        alert.informativeText = reason
        alert.addButton(withTitle: "Quit")
        alert.window.setAccessibilityTitle(title)
        alert.runModal()
        exit(EX_CONFIG)
    }
}

struct SeqDeckApp: App {
    @Environment(\.openWindow) private var openWindow
    @StateObject private var windows = RepositoryWindows(library: LibrarySession(location: try! SeqDeckLauncher.location.get(), lock: try! SeqDeckLauncher.prepared.get()))
    @StateObject private var updates = UpdateNotice.live(preferences: try! SeqDeckLauncher.location.get().preferences)
    @StateObject private var undoRouting = NativeUndoRouting()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    var body: some Scene {
        let _ = delegate.presentRepository = { openWindow(id: RepositoryWindows.primaryScene) }
        let _ = delegate.windows = windows
        let _ = LibrarySession.applicationLibrary = windows.library
        let _ = ImageExportRegistry.windows = windows
        Window("SeqDeck", id: RepositoryWindows.primaryScene) {
            PrimaryRepositoryScene(windows: windows).environmentObject(updates)
        }
        .defaultSize(width: 1280, height: 840)
        WindowGroup("SeqDeck", id: RepositoryWindows.scene, for: UUID.self) { $id in
            if let id, let model = windows.model(for: id) {
                RepositoryWindowView(model: model, windows: windows, id: id).environmentObject(updates)
            }
        }
        .defaultSize(width: 1280, height: 840)
        .handlesExternalEvents(matching: [])
        // Commands are app-wide: register SeqDeckCommands on one scene only, or its menus and items repeat.
        .commands { SeqDeckCommands(windows: windows, undoRouting: undoRouting, library: windows.library, updates: updates) }
        Settings { RepositorySettings(library: windows.library, windows: windows).environmentObject(updates) }
        Window("Keyboard Shortcuts", id: "shortcuts") { ShortcutsView() }.defaultSize(width: 520, height: 640)
        Window("SeqDeck Conventions", id: "conventions") { ConventionsView() }.defaultSize(width: 640, height: 620)

    }
}

/// Commands observe the model directly so enabled states and actions follow
/// repository initialization, selection and tab changes.
struct SeqDeckCommands: Commands {
    @ObservedObject var windows: RepositoryWindows
    @ObservedObject var undoRouting: NativeUndoRouting
    @ObservedObject var library: LibrarySession
    @ObservedObject var updates: UpdateNotice
    @FocusedValue(\.updateCheckAvailable) private var updateCheckAvailable
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { Task { await updates.check(manual: true) } }
                .disabled(updateCheckAvailable != true)
        }
        CommandGroup(replacing: .help) {
            Button("Keyboard Shortcuts") { openWindow(id: "shortcuts") }.keyboardShortcut("/", modifiers: [.command, .option])
            Button("SeqDeck Conventions") { openWindow(id: "conventions") }
        }
        CommandGroup(replacing: .newItem) {
            Button("New Window") { openWindow(id: RepositoryWindows.scene, value: windows.prepareWindow()) }
                .keyboardShortcut("n", modifiers: [.command, .option, .shift])
                .disabled(library.restoring || library.quitBackupRunning || library.terminating)
        }
        RepositoryCommands(model: windows.focusedModel ?? windows.primary, undoRouting: undoRouting,
                           focused: windows.focusedModel != nil)
    }
}

private struct RepositorySettings: View {
    @ObservedObject var library: LibrarySession
    @ObservedObject var windows: RepositoryWindows
    var body: some View { SettingsView(model: windows.settingsModel) }
}

struct RepositoryCommands: Commands {
    @ObservedObject var model: AppModel
    @ObservedObject var undoRouting: NativeUndoRouting
    let focused: Bool
    private var available: Bool { focused && model.initialWorkspaceLoaded }
    @AppStorage(DisplayPreference.lowercase) private var lowercase = false
    @AppStorage(DisplayPreference.baseColors) private var baseColors = BaseColorMode.none
    @AppStorage(DisplayPreference.threeLetter) private var threeLetter = false
    @AppStorage(ViewSetting.showComplement) private var showComplement = true
    @AppStorage(ViewSetting.showTranslations) private var showTranslations = true
    @AppStorage(ViewSetting.showFeatures) private var showFeatures = true
    @AppStorage(ViewSetting.showRuler) private var showRuler = true
    @AppStorage(ViewSetting.hiddenTypes) private var hiddenTypes = ViewSetting.defaultHiddenTypes
    @AppStorage(ViewSetting.mapLabelSize) private var mapLabelSize = MapLabelSize.medium
    @AppStorage(ViewSetting.plasmidLabels) private var plasmidLabels = PlasmidLabelPlacement.automatic
    @AppStorage(ViewSetting.showGC) private var showGC = false
    @AppStorage(ViewSetting.showRepeats) private var showRepeats = false
    @AppStorage(ViewSetting.showORFs) private var showORFs = false
    @AppStorage(ViewSetting.frameTranslation) private var frameTranslation = FrameTranslationMode.none
    @AppStorage(ViewSetting.orfMinimum) private var orfMinimum = ORFSettings.defaultMinimum
    @AppStorage(ViewSetting.orfTable) private var orfTable = 1
    private var noRecord: Bool { model.active == nil }
    var body: some Commands {
            CommandGroup(before: .toolbar) {
                Group {
                    Button("Sequence Map") { model.activeViewMode = .sequence }.keyboardShortcut("1").disabled(noRecord)
                    Button("Linear Map") { model.activeViewMode = .linear }.keyboardShortcut("2").disabled(noRecord)
                    Button("Plasmid Map") { model.activeViewMode = .plasmid }.keyboardShortcut("3").disabled(model.active?.topology != .circular)
                    Button("Map + Sequence") { model.activeViewMode = .split }.keyboardShortcut("4").disabled(noRecord)
                    Divider()
                    Button("Zoom In") { model.zoom(in: true) }.keyboardShortcut("=").disabled(noRecord)
                    Button("Zoom Out") { model.zoom(in: false) }.keyboardShortcut("-").disabled(noRecord)
                    Button("Actual Size") { model.resetZoom() }.keyboardShortcut("0").disabled(noRecord)
                    Button("Zoom to Selection") { model.zoomToSelection() }.keyboardShortcut("0", modifiers: [.command, .option]).disabled(model.sequenceSelection == nil)
                    Divider()
                    Toggle("Show Features", isOn: $showFeatures)
                    Menu("Feature Types") {
                        let types = Array(Set(model.active?.features.map(\.type) ?? [])).sorted()
                        ForEach(types, id: \.self) { type in
                            Toggle(type, isOn: Binding(get: { !ViewSetting.types(hiddenTypes).contains(type) }, set: { show in
                                var hidden = ViewSetting.types(hiddenTypes); if show { hidden.remove(type) } else { hidden.insert(type) }
                                hiddenTypes = ViewSetting.csv(hidden)
                            }))
                        }
                        Divider()
                        Button("Show All Features") { model.showAllFeatures() }
                    }.disabled(noRecord)
                    Toggle("Show Restriction Sites", isOn: $model.showCuts)
                    Toggle("Show Complement Strand", isOn: $showComplement)
                    Toggle("Show Translations", isOn: $showTranslations)
                    AnalysisTrackCommands(model: model, showORFs: $showORFs, translation: $frameTranslation, orfMinimum: $orfMinimum, orfTable: $orfTable)
                    Toggle("Show Ruler", isOn: $showRuler)
                    Divider()
                    Toggle("Lowercase Bases", isOn: $lowercase)
                    Picker("Base Colors", selection: $baseColors) {
                        ForEach(BaseColorMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Toggle("Three-Letter Amino Acids", isOn: $threeLetter)
                    Menu("Map Labels") {
                        Picker("Size", selection: $mapLabelSize) { ForEach(MapLabelSize.allCases) { Text($0.rawValue).tag($0) } }
                        Picker("Plasmid Feature Labels", selection: $plasmidLabels) { ForEach(PlasmidLabelPlacement.allCases) { Text($0.rawValue).tag($0) } }
                    }
                    Toggle("Show GC Plot (Linear Map)", isOn: $showGC)
                    Toggle("Show Repeats and Homopolymers (Linear Map)", isOn: $showRepeats)
                    Divider()
                    Toggle("Show Inspector", isOn: $model.inspectorVisible).keyboardShortcut("i", modifiers: [.command, .option])
                    Toggle("Show Digests", isOn: $model.digestsVisible).keyboardShortcut("e", modifiers: [.command, .shift])
                    Toggle("Show Feature Table", isOn: $model.featureTableVisible).keyboardShortcut("l", modifiers: [.command, .option])
                    Divider()
                }.disabled(!available)
            }
            CommandGroup(replacing: .undoRedo) {
                Group {
                    Button(undoRouting.title(model: model, redo: false)) { undoRouting.perform(model: model, redo: false) }
                        .keyboardShortcut("z").disabled(!undoRouting.enabled(model: model, redo: false))
                    Button(undoRouting.title(model: model, redo: true)) { undoRouting.perform(model: model, redo: true) }
                        .keyboardShortcut("z", modifiers: [.command, .shift]).disabled(!undoRouting.enabled(model: model, redo: true))
                }.disabled(!available)
            }
            CommandGroup(after: .pasteboard) { FeaturePasteMenuItems(model: model).disabled(!available) }
            CommandGroup(after: .pasteboard) { SelectionCopyMenu(model: model).disabled(!available) }
            CommandGroup(replacing: .textFormatting) {
                Group {
                    Button("Copy Reverse Complement") { NSApp.sendAction(#selector(NucleotideView.copyReverseComplement(_:)), to: nil, from: nil) }.keyboardShortcut("c", modifiers: [.command, .shift])
                }.disabled(!available)
            }
            CommandGroup(after: .newItem) {
                Group {
                    NewSequenceMenuItems(model: model)
                    Button("Open Without Importing…") { model.promptOpenScratchFiles() }
                        .disabled(!model.canOpenScratchFiles)
                    Button("Import Sequences…") { model.importFiles() }
                        .keyboardShortcut("i", modifiers: [.command])
                        .disabled(!model.canMutate || model.inTrash)
                    BundleImportMenuItem(model: model)
                    DuplicateMenuItem(model: model)
                    Button("Close Sequence Tab") { if let id = model.activeID { model.requestClose(id) } }
                        .keyboardShortcut("w").disabled(model.activeID == nil || model.busy)
                    Button("Close Window") { model.nativeWindow?.performClose(nil) }
                        .keyboardShortcut("w", modifiers: [.command, .shift])
                    Button("Quick Open…") { model.quickOpenVisible = true }.keyboardShortcut("p").disabled(model.repository == nil || model.busy || model.sheetsLocked)
                    Divider()
                    Button("Back") { model.goBack() }.keyboardShortcut("[").disabled(model.backStack.isEmpty)
                    Button("Forward") { model.goForward() }.keyboardShortcut("]").disabled(model.forwardStack.isEmpty)
                }.disabled(!available)
            }
            CommandGroup(after: .importExport) {
                Group {
                    Button("Export Image…") { model.promptImageExport() }.disabled(!model.canExportImage)
                }.disabled(!available)
            }
            CommandGroup(after: .pasteboard) {
                Group {
                    Button("Copy Image") { model.copyImage() }.keyboardShortcut("c", modifiers: [.command, .option, .shift]).disabled(!model.canExportImage)
                }.disabled(!available)
            }
            CommandMenu("Repository") {
                Group {
                    Button("Export GenBank…") { if let id=model.activeID {model.promptGenBankExport(id)} }.disabled(model.activeID == nil || model.exportBlocker != nil || model.activeIsScratch)
                    SelectionExportMenuItems(model: model)
                    Button("Back Up Repository…") { model.promptBackup() }.disabled(!model.canMutate)
                    Button("Back Up to SeqDeck Backups") { Task { _ = await model.backUp() } }.disabled(!model.canMutate)
                    Button("Restore Repository from Backup…") { model.promptRestore() }.disabled(model.busy || model.library.restoring || model.library.terminating || (model.recoveryError == nil && !model.canMutate))
                    RestoreRecordsMenuItem(model: model)
                    LibraryExportMenuItems(model: model)
                    BundleExportMenuItem(model: model)
                    Button("Show Backups in Finder") { model.showBackups() }
                    BackupMenuItems(model: model)
                    Divider()
                    Button("Open Selected Sequences") { model.openSelected() }.keyboardShortcut("o").disabled(model.selection.isEmpty || model.busy)
                    Button("Rename Selected Sequence…") { if let id = model.selection.first { model.promptRenameRecord(id) } }
                        .keyboardShortcut("r").disabled(model.selection.count != 1 || !model.canMutate)
                    Button("Bulk Rename…") { model.promptBulkRename(model.selection) }.disabled(model.selection.isEmpty || !model.canMutate)
                    Button(model.selectionIsFavorite ? "Remove from Favorites" : "Add to Favorites") { model.toggleFavorites(model.selection) }.disabled(model.selection.isEmpty)
                    Button("Move Selected Sequences…") { model.moveRequest = MoveRequest(target: .records(Array(model.selection)), title: "Move \(model.selection.count) sequences") }
                        .keyboardShortcut("m", modifiers: [.command, .shift]).disabled(model.selection.isEmpty || !model.canMutate)
                    Button("New Folder with Selection…") { model.promptNewFolder(parentID: model.importDestination, moving: model.records.filter { model.selection.contains($0.id) }.map(\.id)) }
                        .disabled(model.selection.isEmpty || !model.canMutate || model.inTrash)
                    Button("Rename Current Folder…") { if let id = model.folderID { model.promptRenameFolder(id) } }
                        .keyboardShortcut("r", modifiers: [.command, .option]).disabled(model.folderID == nil || !model.canMutate)
                }.disabled(!available)
            }
            CommandGroup(after: .textEditing) {
                Group {
                    Divider()
                    Button("Find in Current Location") { model.focusSearch(global: false) }.keyboardShortcut("f", modifiers: [.command, .shift])
                    Button("Search All Sequences") { model.focusSearch(global: true) }.keyboardShortcut("k")
                    Button("Find in Sequence") { model.focusMotifSearch() }.keyboardShortcut("f").disabled(model.active == nil || model.annotationEditor != nil || model.dnaDraft != nil)
                    Button("Find Next") { model.cycleMotif(1) }.keyboardShortcut("g").disabled(!model.motifState.visible)
                    Button("Find Previous") { model.cycleMotif(-1) }.keyboardShortcut("g", modifiers: [.command, .shift]).disabled(!model.motifState.visible)
                    Button("Use Selection for Find") { model.useSelectionForFind() }.keyboardShortcut("e").disabled(model.sequenceSelection == nil)
                    Button("Go To / Select Range…") { model.goToVisible = true }.keyboardShortcut("l").disabled(model.active == nil || model.annotationEditor != nil || model.dnaDraft != nil || model.sheetsLocked)
                }.disabled(!available)
            }
            CommandMenu("Workspace") {
                Group {
                    Button("Annotate Selection…") {model.editAnnotation(create:true)}.keyboardShortcut("n",modifiers:[.command,.option]).disabled(model.annotationRegion == nil || model.comparisonVisible || (model.active.map { !model.canEditAnnotation($0) } ?? true))
                    Button("Edit Selected Annotation…") {model.editAnnotation()}.keyboardShortcut("e", modifiers: [.command, .option]).disabled(model.selectedFeatureID == nil || (model.active.map { !model.canEditAnnotation($0) } ?? true))
                    Toggle("Edit Feature Boundaries", isOn: Binding(get: { model.boundaryEditingOn }, set: { _ in model.toggleBoundaryEditing() }))
                        .keyboardShortcut("j", modifiers: [.command, .option]).disabled(model.boundaryEditingBlocker != nil || !model.canMutate || model.dnaDraft != nil)
                    // DNA operations (DNAOperationsModel.swift)
                    Toggle("Edit DNA", isOn: Binding(get: { model.activeDNADraft != nil }, set: { _ in model.toggleDNAEditing() }))
                        .keyboardShortcut("e", modifiers: [.command, .control]).disabled(model.activeDNADraft == nil && (model.dnaEditingBlocker != nil || !model.canMutate))
                    Button("Set Origin…") { model.promptSetOrigin() }.disabled(model.setOriginBlocker != nil || !model.canMutate)
                    Button("Reverse Complement…") { model.reviewReverseComplement() }.disabled(model.wholeRecordOperationBlocker != nil || !model.canMutate)
                    Button("Set Topology…") { model.promptSetTopology() }.disabled(model.wholeRecordOperationBlocker != nil || !model.canMutate)
                    Divider()
                    Button("Compare Sequences…") { model.showComparison() }.keyboardShortcut("a", modifiers: [.command, .shift]).disabled(model.active == nil || model.dnaDraft != nil)
                    Button("Record History…") { model.showRecordHistory() }.keyboardShortcut("y", modifiers: [.command, .option]).disabled(model.active == nil || model.busy || model.activeIsScratch)
                    Button("Annotate from My Library…") { model.annotateFromLibrary() }.disabled(!model.canAnnotateFromLibrary)
                    Button("Next Sequence Tab") { model.cycleTab(1) }.keyboardShortcut("]", modifiers: [.command, .shift]).disabled(model.tabs.isEmpty || model.busy)
                    Button("Previous Sequence Tab") { model.cycleTab(-1) }.keyboardShortcut("[", modifiers: [.command, .shift]).disabled(model.tabs.isEmpty || model.busy)
                    Divider()
                    Toggle("Show Repository Browser", isOn: $model.browserVisible).keyboardShortcut("b", modifiers: [.command, .option])
                    Picker("Appearance", selection: $model.appearance) {
                        ForEach(AppAppearance.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Button("Show Repository in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([model.databaseURL])
                    }
                }.disabled(!available)
            }
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var windows: RepositoryWindows? {
        didSet {
            guard let windows, !earlyFileOpens.isEmpty else { return }
            let batches = earlyFileOpens
            earlyFileOpens = []
            for urls in batches { windows.openFiles(urls) }
        }
    }
    private var earlyFileOpens: [[URL]] = []
    var presentRepository: (() -> Void)?
    /// Finder "Open With" and Dock drops; files are imported as durable copies.
    func application(_ application: NSApplication, open urls: [URL]) {
        if let windows { windows.openFiles(urls) }
        else { earlyFileOpens.append(urls) }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply { windows?.terminationReply() ?? .terminateNow }
    func applicationDidFinishLaunching(_ notification: Notification) {
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(keyWindowChanged), name: name, object: nil)
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async { [weak self] in
            if !NSApp.windows.contains(where: { $0.isVisible }) { self?.presentRepository?() }
            #if DEBUG
            if let windows = self?.windows {
                Task { [weak self] in
                    await Phase5StartupAcceptance.runIfRequested(windows: windows) { urls in
                        self?.application(NSApp, open: urls)
                    }
                }
            }
            #endif
        }
    }
    @MainActor @objc private func keyWindowChanged(_: Notification) {
        DispatchQueue.main.async { [weak self] in self?.windows?.refreshCommandFocus() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
