import AppKit
import SwiftUI
import SeqDeckCore

struct MoveRequest: Identifiable {
    enum Target { case records([String]), folder(String) }
    let id = UUID()
    let target: Target
    let title: String
}

enum SequenceViewMode: String, CaseIterable { case sequence = "Sequence Map", linear = "Linear Map", plasmid = "Plasmid Map", split = "Map + Sequence" }

@MainActor final class AppModel: ObservableObject {
    // Multiple windows
    let library: LibrarySession
    let initialWorkspace: WorkspaceState
    var pendingLibraryChange: LibraryChangeNotice?
    var libraryChangeTask: Task<Void, Never>?
    weak var nativeWindow: NSWindow?
    var closingWindow = false
    /// False once this window is closing or closed; `RepositoryWindows.didClose` unregisters its model.
    var windowIsOpen: Bool { !closingWindow && library.workspaces.contains { $0 === self } }
    var mapExportCanvas: MapExportCanvas?
    var gelExportCanvas: GelExportCanvas?
    var appearance: AppAppearance {
        get { library.appearance }
        set {
            library.appearance = newValue
            library.appearanceDefaults.set(newValue.rawValue, forKey: "appearance")
            NSApp?.appearance = newValue.native
            library.notify()
        }
    }
    @Published var annotationEditor:AnnotationEditorRequest?
    @Published var annotationUndo:AnnotationUndoState?
    @Published var browserVisible = true
    @Published var folders: [Folder] = []
    @Published var records: [RecordSummary] = []
    /// Display order of the library table. IDs, not positions, still drive every action.
    @Published var recordSort = [KeyPathComparator(\RecordSummary.name, comparator: .localizedStandard)] {
        didSet { if oldValue != recordSort { records = sortSummaries(records) } }
    }
    /// Pointer readouts; deliberately not @Published on the model.
    let hover = HoverState()
    /// Visible sequence rows for the split view's map indicator; not @Published either.
    let viewport = ViewportState()
    /// Homopolymer and repeat tracks per record, computed off the main thread on request.
    var compositionTasks: [String: Task<Void, Never>] = [:]
    @Published var compositionTracks: [String: CompositionTrack] = [:]
    // ORFs and translation
    /// ORFs per record, found off the main thread; each result is keyed by checksum, topology and settings.
    var orfTasks: [String: Task<Void, Never>] = [:]
    @Published var orfResults: [String: ORFResult] = [:]
    @Published var orfAnnotation: ORFAnnotationRequest?
    @Published var orfListVisible = false
    @Published var location = "all" {
        didSet {
            selection = []
            if oldValue != location {
                globalSearch = false
                if !navigatingHistory { backStack.append(oldValue); forwardStack = [] }
            }
            saveWorkspace()
        }
    }
    /// Back/forward location history (⌘[ / ⌘]); session only.
    @Published var backStack: [String] = []
    @Published var forwardStack: [String] = []
    var navigatingHistory = false
    /// The transient tab the next single-click replaces; nil when every tab is pinned.
    @Published var previewID: String?
    @Published var quickLookID: String?
    @Published var quickOpenVisible = false
    @Published var folderCounts = FolderCounts()
    /// Files handed over by Finder or the Dock before the library finished opening.
    var pendingImports: [PendingImport] = []
    @Published var search = ""
    @Published var globalSearch = false
    @Published var searchFocusRequest = 0
    // Library organization
    @Published var searchScope = LibrarySearchScope.names
    @Published var sequenceSearchIUPAC = false
    @Published var sequenceSearchStrands = StrandScope.both
    @Published var sequenceMatches: [String: Int] = [:]
    @Published var sequenceSearchRunning = false
    @Published var sequenceSearchFailure: String?
    /// Session-only; never saved.
    @Published var libraryFilters = LibraryFilters()
    @Published var includeSubfolders = false
    /// Per-library display preference keyed by database path; stale IDs are ignored.
    var favorites: Set<String> { library.favorites }
    @Published var favoriteCount = 0
    @Published var bulkRename: BulkRenameRequest?
    var libraryUndo: LibraryUndoJournal {
        get { library.libraryUndo }
        set { library.libraryUndo = newValue; library.notify() }
    }
    var libraryPreferences: UserDefaults { library.preferences }
    var sequenceSearchTask: Task<Void, Never>?
    var sequenceSearchToken = UUID()
    var findPrefills: [String: String] = [:]
    var annotationStep = LibraryUndoJournal.Step.new
    @Published var selection = Set<String>()
    @Published var tabs: [DNARecord] = [] { didSet { saveWorkspace() } }
    @Published var activeID: String? {
        didSet {
            if holdDNADraftSwitch(from: oldValue) { return }
            if activeID != oldValue { adoptDisplayedSelection() }
            annotationUndo = nil
            saveWorkspace()
            Task { await refreshAnnotationUndo() }
        }
    }
    @Published var inspectorVisible = true { didSet { saveWorkspace() } }
    @Published var canvasGeneration = 0
    var selectedBases: Range<Int>? {
        get { sequenceSelection?.ranges.count == 1 ? sequenceSelection?.ranges.first : nil }
        set {
            if let range = newValue, let record = active, let region = SequenceRegion(start: range.lowerBound, count: range.count, length: record.summary.length, circular: false) { chooseSequence(SequenceSelection(region: region)) }
            else { updateInspection { $0.coordinates.clear() } }
        }
    }
    var selectedFeatureID: String? {
        get { if case .feature(let id) = sequenceSelection?.source { return id }; return nil }
        set { if let newValue { chooseFeature(newValue) } else if selectedFeatureID != nil { updateInspection { $0.coordinates.clear() } } }
    }
    var selectedSite: RestrictionSite? {
        get { inspection.selectedSite }
        set { updateInspection { $0.selectedSite = newValue } }
    }
    var selectedFragment: DigestFragment? {
        get { inspection.selectedFragment }
        set { updateInspection { $0.selectedFragment = newValue } }
    }
    @Published var motifFocusRequest = 0
    @Published var sequenceFocusRequest = 0
    var motifTasks: [String: Task<Void, Never>] = [:]
    var gcPrefixes: [String: [Int]] = [:]
    var nucleotideCache: [String: (String, [UInt8])] = [:]
    @Published var inspectionStates: [String: RecordInspectionState] = [:]
    @Published var comparisons: [String: ComparisonSession] = [:]
    var inspection: RecordInspectionState { activeID.flatMap { inspectionStates[$0] } ?? RecordInspectionState() }
    func updateInspection(_ mutate: (inout RecordInspectionState) -> Void) {
        guard let activeID else { return }
        var state = inspectionStates[activeID] ?? RecordInspectionState()
        mutate(&state)
        storeInspection(state, for: activeID)
    }
    var comparisonVisible: Bool {
        get { inspection.comparisonVisible }
        set { updateInspection { $0.comparisonVisible = newValue } }
    }
    @Published var viewModes: [String: SequenceViewMode] = [:]
    @Published var showCuts = true
    @Published var digestsVisible = false
    /// Region filter shared by the Digests panel and "Find Enzymes in Selection".
    @Published var digestRegionFilter: CutRegionFilter = .anywhere
    @Published var goToVisible = false
    @Published var featureTableVisible = false
    /// Rows selected in the feature table (the basis for multi-feature operations).
    @Published var featureTableSelection = Set<String>()
    // Direct manipulation
    /// Edit Feature Boundaries (⌥⌘J): the selected feature's ends drag to resize it. Session only.
    @Published var boundaryEditing = false
    private var enzymeSelections: [String: Set<String>] = [:]
    var selectedEnzymes: Set<String> {
        get { activeID.flatMap { enzymeSelections[$0] } ?? [] }
        set { if let activeID { enzymeSelections[activeID] = newValue; objectWillChange.send() } }
    }
    @Published var restrictionResults: [String: [String: [RestrictionSite]]] = [:]
    private var restrictionChecksums: [String: String] = [:]
    var digestResult: DigestResult? {
        get { inspection.digestResult }
        set { updateInspection { $0.digestResult = newValue } }
    }
    var digestWorkspace: Bool {
        get { inspection.digestWorkspace }
        set { updateInspection { $0.digestWorkspace = newValue } }
    }
    var gelVisible: Bool {
        get { inspection.gelVisible }
        set { updateInspection { $0.gelVisible = newValue } }
    }
    // Virtual gel
    /// Ladder lanes for every gel this session: the first left of the samples, an optional second right. Not saved.
    @Published var gelLadderIDs = [GelSession.defaultLadder]
    // Record panels
    @Published var recordHistory: RecordHistoryRequest?
    @Published var libraryAnnotation: LibraryAnnotationRun?
    var libraryAnnotationTask: Task<Void, Never>?
    // Import review and backups
    /// The import being read or reviewed; `importReview` presents its sheet once it needs a decision.
    var importReviewPending: ImportReview?
    @Published var importReview: ImportReview?
    /// Newest deliberate backup in this library's Backups folder, read off the main thread.
    var lastBackup: BackupFile? { library.lastBackup }
    @Published var backupVerification: BackupVerificationRequest?
    var quitBackupRunning: Bool { library.quitBackupRunning }
    // Selection and library export
    @Published var libraryExport: LibraryExportSession?
    /// The newest Copy As ▸ Rich Text request; an older one finishing later is dropped.
    var richTextToken: UUID?
    // Image export
    /// Last-used image export choices; session only.
    var imageExportOptions = ImageExportOptions()
    @Published var imageExportProgress: ImageExportProgress?
    var imageExportTask: Task<Void, Never>?
    var imageExportRecordID: String?
    var imageExportToken: UUID?
    /// Export Selections from their Save panel until each file is published or fails.
    var selectionExports = 0
    /// File providers of drops this window accepted that are still loading; their URLs arrive in
    /// this window's import queue, so it must not close (or the app quit) before they do.
    var dropsLoading = 0
    // Paste with features
    /// The open Paste with Features preview; its choices and plans live on the session object.
    @Published var featurePaste: FeaturePasteSession?
    // Edit DNA and DNA operations (DNAOperationsModel.swift)
    /// The Edit DNA draft: one at a time, bound to its record. Session only; never saved.
    @Published var dnaDraft: DNADraftSession?
    /// The pre-commit review of Edit DNA, Set Origin or Reverse Complement.
    @Published var dnaReview: DNAReviewSession?
    @Published var topologyChange: TopologyChangeSession?
    // Paste, duplicate, notes and Scratchpad
    var recordNotesDrafts: [String: RecordNotesDraft] = [:]
    /// Unsaved scratch tabs by tab ID. Session only: never in the workspace or the repository.
    @Published var scratchTabs: [String: ScratchTab] = [:]
    var scratchTabCount = 0
    @Published var pasteSequence: PasteSequenceRequest?
    @Published var scratchDetails: ScratchDetailsRequest?
    @Published var duplicateRequest: DuplicateRequest?
    // Share bundles and selective restore (BundleExchange.swift, BackupRecordRestore.swift)
    @Published var bundleImport: BundleImportSession?
    @Published var bundleExport: BundleExportSession?
    @Published var backupRecordRestore: BackupRecordRestoreSession?
    @Published var error: String?
    /// Finder and Dock opens wait for the library; they flush when work finishes.
    @Published var busy = false {
        didSet {
            if oldValue && !busy { scheduleLibraryChanges(); flushPendingOpens() }
        }
    }
    @Published var message = "Local repository"
    @Published var moveRequest: MoveRequest?
    var repository: Repository? { library.repository }
    var recoveryError: String? { library.recoveryError }
    var databaseURL: URL { library.databaseURL }
    var workspaceURL: URL { library.workspaceURL }
    var libraryDirectory: URL { library.directory }
    var backupDirectory: URL { library.backupDirectory }
    var refreshGeneration = 0
    private var completedRefreshGeneration = 0
    var contentGeneration = 0
    private(set) var workspaceReady = false
    // Full restore temporarily clears workspaceReady without unmounting the workspace.
    @Published private(set) var initialWorkspaceLoaded = false
    private var workspaceStartTask: Task<Void, Never>?
    #if DEBUG
    var recoverySmokeStarted = false
    #endif
    var active: DNARecord? { tabs.first { $0.id == activeID } }
    var activeViewMode: SequenceViewMode {
        get {
            let choice = activeID.flatMap { viewModes[$0] } ?? .sequence
            return choice == .plasmid && active?.topology != .circular ? .sequence : choice
        }
        set {
            guard let activeID, newValue != .plasmid || active?.topology == .circular else { return }
            viewModes[activeID] = newValue; objectWillChange.send()
        }
    }
    var activeRestrictionResults: [String: [RestrictionSite]] { activeID.flatMap { restrictionResults[$0] } ?? [:] }
    /// Enzymes with exactly one recognition event on the active record.
    var uniqueEnzymes: Set<String> { Set(activeRestrictionResults.lazy.filter { $0.value.count == 1 }.map(\.key)) }
    var visibleSites: [RestrictionSite] {
        guard showCuts else { return [] }
        return selectedEnzymes.sorted().flatMap { activeRestrictionResults[$0] ?? [] }
    }
    func analyze(_ record: DNARecord) {
        let id = record.id, checksum = record.sha256 + ":" + record.topology.rawValue
        guard restrictionChecksums[id] != checksum else { return }
        restrictionChecksums[id] = checksum
        restrictionResults[id] = nil
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = RestrictionAnalysis.analyze(bases: record.bases, topology: record.topology)
            await self?.storeRestriction(result, id: id, checksum: checksum)
        }
    }
    private func storeRestriction(_ result: [String: [RestrictionSite]], id: String, checksum: String) {
        guard restrictionChecksums[id] == checksum,
              tabs.contains(where: { $0.id == id && $0.sha256 + ":" + $0.topology.rawValue == checksum }) else { return }
        restrictionResults[id] = result
        // Maps start with unique 6+ cutters; the panel can clear or replace them.
        if enzymeSelections[id] == nil { enzymeSelections[id] = EnzymeSet.uniqueSixPlus.names(results: result) }
    }
    /// GC prefix sums for the record, shared by selection GC and the GC plot.
    func gcPrefix(for record: DNARecord) -> [Int] {
        if let cached = gcPrefixes[record.id], cached.count == record.summary.length + 1, nucleotideCache[record.id]?.0 == record.sha256 { return cached }
        let bytes = nucleotideCache[record.id].flatMap { $0.0 == record.sha256 ? $0.1 : nil } ?? Array(record.bases.utf8)
        nucleotideCache[record.id] = (record.sha256, bytes)
        var prefix = [Int](); prefix.reserveCapacity(bytes.count + 1); prefix.append(0)
        for byte in bytes { prefix.append(prefix.last! + (byte == 67 || byte == 71 ? 1 : 0)) }
        gcPrefixes[record.id] = prefix
        return prefix
    }
    func requestComposition(_ record: DNARecord) {
        let id = record.id, checksum = record.sha256
        if compositionTracks[id]?.checksum == checksum { return }
        compositionTracks[id] = CompositionTrack(checksum: checksum)
        let circular = record.topology == .circular
        compositionTasks[id]?.cancel()
        compositionTasks[id] = Task.detached(priority: .utility) { [weak self] in
            let bytes = Array(record.bases.utf8)
            let homopolymers = SequenceComposition.homopolymers(bytes, minimum: 8, circular: circular)
            guard !Task.isCancelled, let repeats = try? SequenceComposition.repeats(bytes, minimum: 16), !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard !Task.isCancelled, let self, self.compositionTracks[id]?.checksum == checksum else { return }
                self.compositionTasks[id] = nil
                self.compositionTracks[id] = CompositionTrack(checksum: checksum, homopolymers: homopolymers, repeats: repeats, ready: true)
            }
        }
    }
    func runDigest() {
        guard let record = active else { return }
        pinActiveTab()
        let enzymes = RestrictionCatalog.enzymes.filter { selectedEnzymes.contains($0.name) }
        guard !enzymes.isEmpty else { return }
        digestResult = VirtualDigest.run(length: record.summary.length, topology: record.topology,
            sites: enzymes.flatMap { activeRestrictionResults[$0.name] ?? [] }, enzymes: enzymes)
        selectedFragment = nil
        digestWorkspace = true; gelVisible = false
    }
    func selectFragment(_ fragment: DigestFragment) {
        if let record = active, let region = SequenceRegion(start: fragment.start, count: fragment.length, length: record.summary.length, circular: record.topology == .circular) {
            chooseSequence(SequenceSelection(region: region, source: .digest), reveal: true)
        }
        selectedFragment = fragment
        digestWorkspace = false
    }
    var inTrash: Bool { !globalSearch && location == "trash" }
    var folderID: String? { ["all", "root", "trash", "favorites", Self.scratchpadLocation].contains(location) ? nil : location }
    var locationName: String {
        switch location {
        case "trash": return "Trash"
        case "root": return "Repository Root"
        case "all": return "All Sequences"
        case "favorites": return "Favorites"
        case Self.scratchpadLocation: return "Scratchpad"
        default: return folderDisplayPath(folderID)
        }
    }
    var resultLocationName: String { globalSearch ? "Global Search" : locationName }
    var canMutate: Bool { repository != nil && !busy && !quitBackupRunning && !library.restoring && !library.terminating && !closingWindow && workspaceReady }
    /// A full restore's reset or an approved quit would discard what is typed in a sheet, so none
    /// opens meanwhile. Unlike `canMutate`, ordinary busy work leaves scratch tabs editable.
    var sheetsLocked: Bool { library.restoring || library.terminating }
    /// Why an export cannot start or write now, or nil. Exports only read the library, but a full
    /// restore replaces it and an approved quit ends the app in every window; `busy` is this window's.
    var exportBlocker: String? {
        if library.restoring { return "the library is being restored." }
        if quitBackupRunning { return "SeqDeck is backing up before quitting." }
        if library.terminating { return "SeqDeck is quitting." }
        if busy { return "SeqDeck is busy." }
        return nil
    }
    /// True when `action` can export now; otherwise shows why, like a failed export. `saving` once
    /// a destination was chosen. A closed window's model is out of restore's and quit's sight, so
    /// its export never starts.
    func exportAllowed(_ action: String, saving: Bool = false) -> Bool {
        guard windowIsOpen else { return false }
        guard let blocker = exportBlocker else { return true }
        error = "\(action) is unavailable: \(blocker)" + (saving ? " Nothing was exported." : "")
        return false
    }
    /// A sheet that takes typing may be requested before SwiftUI attaches it, so restore, quit
    /// and close treat the request as an open sheet.
    var typingSheetRequested: Bool {
        pasteSequence != nil || scratchDetails != nil || annotationEditor != nil || dnaReview != nil || duplicateRequest != nil
            || bulkRename != nil || orfAnnotation != nil || featurePaste != nil || moveRequest != nil || libraryAnnotation != nil
            || goToVisible || quickOpenVisible
    }

    convenience init(databaseURL: URL) {
        let library: LibrarySession
        if let current = LibrarySession.applicationLibrary,
           databaseURL.standardizedFileURL == current.databaseURL.standardizedFileURL {
            library = current
        } else {
            library = LibrarySession(databaseURL: databaseURL)
        }
        self.init(library: library, workspace: WorkspaceList.load(from: library.workspaceURL).windows[0])
    }

    init(library: LibrarySession, workspace: WorkspaceState = WorkspaceState()) {
        self.library = library
        initialWorkspace = workspace
        library.register(self)
    }

    func start() async {
        await library.open()
        if let workspaceStartTask {
            await workspaceStartTask.value
            return
        }
        guard !initialWorkspaceLoaded, !library.terminating, !closingWindow, let repository else { return }
        busy = true
        let task = Task {
            defer {
                busy = false
                initialWorkspaceLoaded = true
                workspaceStartTask = nil
                library.windows?.flushPendingFiles()
            }
            do {
                applyWorkspace(try await repository.recoverWorkspace(initialWorkspace))
                await refresh()
                refreshBackupStatus()
                workspaceReady = true
                saveWorkspace()
            } catch {
                self.error = error.localizedDescription
                await refresh()
                workspaceReady = true
            }
        }
        workspaceStartTask = task
        await task.value
    }

    private func applyWorkspace(_ recovered: RecoveredWorkspace) {
        location = recovered.state.location
        tabs = keepingScratchTabs(recovered.tabs)
        activeID = recovered.state.activeID
        inspectorVisible = recovered.state.inspectorVisible
        for record in tabs {
            analyze(record)
            if rebindComparison(record) { inspectionStates[record.id]?.comparisonVisible = false }
        }
    }

    func saveWorkspace() {
        guard workspaceReady else { return }
        do {
            if let windows = library.windows { try windows.saveWorkspaces() }
            else { try WorkspaceList(windows: [workspaceState]).save(to: workspaceURL) }
        }
        catch { message = "Workspace preferences could not be saved: \(error.localizedDescription)" }
    }

    var workspaceState: WorkspaceState {
        // Scratch tabs are unsaved and never reopened; the workspace stays ID-only.
        WorkspaceState(location: location, tabIDs: tabs.map(\.id).filter { !ScratchTab.isScratchID($0) },
                       activeID: ScratchTab.isScratchID(activeID) ? nil : activeID, inspectorVisible: inspectorVisible)
    }

    func folderDisplayPath(_ id: String?) -> String {
        guard let id else { return "Repository root" }
        let byID = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0) })
        var current: String? = id, parts: [String] = [], seen = Set<String>()
        while let key = current, let folder = byID[key], seen.insert(key).inserted {
            parts.append(folderLabel(folder))
            current = folder.parentID
        }
        return parts.reversed().joined(separator: " / ")
    }

    func folderLabel(_ folder: Folder) -> String {
        let ambiguous = folders.contains { $0.id != folder.id && $0.parentID == folder.parentID && $0.name.localizedCaseInsensitiveCompare(folder.name) == .orderedSame }
        return folder.name + (ambiguous ? " · \(folder.id.prefix(6))" : "")
    }

    func allowedFolderDestinations(for target: MoveRequest.Target) -> [Folder] {
        guard case .folder(let movingID) = target else { return folders }
        let byID = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0) })
        return folders.filter { folder in
            var current: String? = folder.id, seen = Set<String>()
            while let id = current {
                if id == movingID || !seen.insert(id).inserted { return false }
                current = byID[id]?.parentID
            }
            return true
        }
    }

    func focusSearch(global: Bool) {
        globalSearch = global
        selection = []
        searchFocusRequest += 1
    }

    func sortSummaries(_ records: [RecordSummary]) -> [RecordSummary] {
        let defaultSort = [KeyPathComparator(\RecordSummary.name, comparator: .localizedStandard)]
        if recordSort == defaultSort {
            return records.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        return records.sorted(using: recordSort)
    }

    /// `rescanSequence: false` is for changes that cannot alter stored DNA (annotation
    /// commits): DNA results keep their hits and only their summaries are reloaded.
    func refresh(rescanSequence: Bool = true) async {
        guard repository != nil else { return }
        refreshGeneration += 1
        let generation = refreshGeneration
        let query = libraryQuery, sequence = sequenceSearchInput
        let keepScan: Bool = { if case .ready = sequence { return !rescanSequence }; return false }()
        // A running DNA scan holds the repository actor; stop it before queuing reads.
        if !keepScan { sequenceSearchTask?.cancel() }
        defer { if generation == refreshGeneration { completedRefreshGeneration = generation } }
        do {
            let catalog = try await library.catalog()
            try Task.checkCancellation()
            var listed = query; listed.ids = Set(sequenceMatches.keys)
            let records = sequence == .inactive ? try await library.records(matching: query)
                : keepScan && sequenceSearchTask == nil && !sequenceMatches.isEmpty ? try await library.records(matching: listed) : []
            try Task.checkCancellation()
            guard generation == refreshGeneration else {
                // A newer refresh (for example the view's location-change refresh) owns the
                // result. Callers that awaited this one, such as mutations, still return only
                // once the library listing reflects their change.
                for _ in 0..<400 where completedRefreshGeneration < generation { try? await Task.sleep(for: .milliseconds(5)) }
                return
            }
            folders = catalog.folders
            folderCounts = catalog.counts
            favoriteCount = catalog.favoriteCount
            if keepScan {
                // A running scan delivers its own results; otherwise refresh the listed summaries.
                if sequenceSearchTask == nil && !sequenceMatches.isEmpty {
                    self.records = sortSummaries(records.filter { sequenceMatches[$0.id] != nil })
                    selection.formIntersection(Set(self.records.map(\.id)))
                }
                return
            }
            if case .ready(let pattern) = sequence { startSequenceSearch(pattern, in: query); return }
            showListing(records)
        } catch is CancellationError {
        } catch { self.error = error.localizedDescription }
    }

    /// Metadata changes reload immutable snapshots; IDs and nucleotide data remain
    /// the same. No async open started before a mutation may repopulate stale tabs.
    private func synchronizeTabs() async throws {
        guard let repository else { return }
        let recovered = try await repository.recoverWorkspace(workspaceState)
        tabs = keepingScratchTabs(recovered.tabs)
        let nextID = isScratchTab(activeID) ? activeID : recovered.state.activeID
        if nextID != activeID { activeID = nextID }
        await refreshAnnotationUndo()
        for record in tabs {
            analyze(record)
            if rebindComparison(record) { inspectionStates[record.id]?.comparisonVisible = false }
        }
    }

    func createFolder(_ name: String) async {
        guard canMutate, let repository else { return }
        busy = true
        defer { busy = false }
        do {
            let id = try await repository.createFolder(name: name, parentID: folderID)
            library.didCommit(from: self, ids: [])
            globalSearch = false
            location = id
            await refresh()
        } catch { self.error = error.localizedDescription }
    }

    func importFiles(scratch: Bool? = nil) {
        guard canMutate, importReviewPending == nil else { NSSound.beep(); return }
        let scratch = scratch ?? inScratchpad
        let panel = NSOpenPanel()
        panel.title = "Import DNA · FASTA, GenBank or SnapGene"
        panel.message = "Import into \(scratch ? "the Scratchpad" : importDestination.map(folderDisplayPath) ?? "Repository root"). Files are checked for duplicates first; you can review them before anything is stored."
        panel.allowedContentTypes = ImportReview.panelTypes
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        reviewImport(panel.urls, destination: scratch ? nil : importDestination, scratch: scratch)
    }

    func importURLs(_ urls: [URL], destination: String?) async {
        guard canMutate, let repository else { return }
        busy = true
        defer { busy = false }
        do {
            let ids = try await repository.importSequences(urls: urls, folderID: destination)
            library.didCommit(from: self, ids: Set(ids))
            message = "Imported \(ids.count) sequences"
            await refresh()
            selection = Set(ids).intersection(Set(records.map(\.id)))
            if let first = ids.first { await open(first, duringOperation: true) }
        } catch { self.error = error.localizedDescription }
    }

    /// `preview` opens a transient tab that the next preview replaces (single-click
    /// browsing); any other open pins it.
    func open(_ id: String, duringOperation: Bool = false, preview: Bool = false) async {
        guard let repository, !busy || duringOperation else { return }
        if tabs.contains(where: { $0.id == id }) {
            activeID = id; if !preview && previewID == id { previewID = nil }
            // Already the active tab, so no activeID change fills Find from a DNA search.
            prefillFindFromLibrarySearch(); return
        }
        let generation = contentGeneration
        do {
            let record = try await repository.record(id: id)
            guard generation == contentGeneration else { return }
            if !tabs.contains(where: { $0.id == id }) {
                if preview, let old = previewID, old != id, let index = tabs.firstIndex(where: { $0.id == old }) {
                    discardTabState(old); tabs[index] = record
                } else { tabs.append(record) }
            }
            previewID = preview ? id : (previewID == id ? nil : previewID)
            activeID = id
            analyze(record)
        } catch { self.error = error.localizedDescription }
    }

    /// Opens tabs in the table's display order, not identifier order.
    func open(ids: Set<String>) {
        let ordered = records.filter { ids.contains($0.id) }.map(\.id)
        Task { for id in ordered { await open(id) } }
    }

    func openSelected() {
        let ids = records.filter { selection.contains($0.id) }.map(\.id)
        Task { for id in ids { await open(id) } }
    }

    func close(_ id: String) {
        guard recordNotesDrafts[id]?.dirty != true, confirmCloseScratchTab(id) else { return }
        contentGeneration += 1
        let index = tabs.firstIndex { $0.id == id } ?? 0
        tabs.removeAll { $0.id == id }
        discardTabState(id)
        if previewID == id { previewID = nil }
        if activeID == id { activeID = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id }
    }
    /// Per-tab analysis, search, comparison and undo session state for a closing tab.
    func discardTabState(_ id: String) {
        compositionTasks[id]?.cancel(); compositionTasks[id] = nil
        restrictionResults[id] = nil; restrictionChecksums[id] = nil; viewModes[id] = nil; enzymeSelections[id] = nil; compositionTracks[id] = nil
        if !ScratchTab.isScratchID(id), !library.workspaces.contains(where: { $0.tabs.contains(where: { $0.id == id }) && $0 !== self }) {
            Task { await repository?.discardAnnotationHistory(recordID: id) }
        }
        comparisons[id]?.cancel(); comparisons[id] = nil; inspectionStates[id] = nil
        motifTasks[id]?.cancel(); motifTasks[id] = nil; nucleotideCache[id] = nil; gcPrefixes[id] = nil
        discardORFs(id)
        // Its Find state is gone, so reopening it from a DNA search fills Find again.
        findPrefills[id] = nil
        richTextToken = nil
        recordNotesDrafts[id] = nil
        discardDNADraft(for: id)
        if imageExportRecordID == id { cancelImageExport() }
        clearImageExport(recordID: id)
    }
    /// Turning the preview tab into a normal tab (editing, digesting, comparing, or an explicit open).
    func pinActiveTab() { if previewID != nil && previewID == activeID { previewID = nil } }

    func cycleTab(_ delta: Int) {
        guard !tabs.isEmpty else { return }
        let current = tabs.firstIndex { $0.id == activeID } ?? 0
        activeID = tabs[(current + delta + tabs.count) % tabs.count].id
    }

    func changeTrash(ids explicitIDs: [String]? = nil, restore explicitRestore: Bool? = nil) async {
        guard canMutate, let repository else { return }
        let ids = explicitIDs ?? Array(selection), restore = explicitRestore ?? inTrash
        guard !ids.isEmpty, !library.draftBlocksTrash(ids, from: self) else { return }
        busy = true
        contentGeneration += 1
        defer { busy = false }
        do {
            try await journalTrash(ids: ids, restore: restore, in: repository)
            library.didCommit(from: self, ids: Set(ids))
            for id in ids { close(id) }
            message = "\(restore ? "Restored" : "Moved to Trash:") \(ids.count) sequences"
            await refresh()
        } catch { self.error = error.localizedDescription }
    }

    func renameRecord(id: String, name: String, expectedCurrentVersionID: String? = nil) async {
        await metadataMutation(ids: [id]) { try await self.journalRename(id: id, name: name, expectedCurrentVersionID: expectedCurrentVersionID, in: $0) }
    }
    func renameFolder(id: String, name: String) async {
        await metadataMutation { try await self.journalFolder(id: id, name: name, in: $0) }
    }
    func moveRecords(ids: [String], folderID: String?) async {
        await metadataMutation(ids: Set(ids)) { try await self.journalMove(ids: ids, to: folderID, in: $0) }
    }
    func moveFolder(id: String, parentID: String?) async {
        await metadataMutation { try await self.journalFolder(id: id, parentID: .some(parentID), in: $0) }
    }
    func deleteFolder(id: String) async {
        await metadataMutation(ids: []) { try await $0.deleteEmptyFolder(id: id) }
        if !folders.contains(where: { $0.id == location }) && folderID != nil { location = "all"; await refresh() }
    }

    func metadataMutation(ids: Set<String>? = nil, _ operation: (Repository) async throws -> Void) async {
        guard canMutate, let repository else { return }
        busy = true
        contentGeneration += 1
        defer { busy = false }
        do {
            try await operation(repository)
            library.didCommit(from: self, ids: ids)
            await refresh()
            try await synchronizeTabs()
        } catch { self.error = error.localizedDescription }
    }

    @discardableResult func backUp(to destination: URL? = nil) async -> URL? {
        guard canMutate, let repository else { return nil }
        busy = true
        defer { busy = false }
        do {
            let url = try await repository.backup(to: destination)
            message = "Backup saved: \(url.lastPathComponent)"
            refreshBackupStatus()
            return url
        } catch { self.error = error.localizedDescription; return nil }
    }

    func restoreBackup(from url: URL) async {
        guard canMutate, let repository else { return }
        let models = library.workspaces
        // The reset cancels import previews and drops queued opens, so a Finder open or drop would vanish.
        guard library.dropsLoading == 0, !models.contains(where: {
            !$0.pendingImports.isEmpty || $0.importReviewPending != nil || $0.importReview != nil || $0.bundleImport != nil
        }) else {
            error = "Finish or cancel the import in every SeqDeck window before restoring. Restoring now would drop files still waiting to be imported."
            return
        }
        guard !models.contains(where: {
            $0.dnaDraft != nil || $0.recordNotesDrafts.values.contains(where: \.dirty) || $0.busy || $0.nativeWindow?.attachedSheet != nil || $0.typingSheetRequested
                || $0.libraryExport?.running == true || $0.imageExportTask != nil || $0.selectionExports > 0
        }) else {
            error = "Finish working in every SeqDeck window before restoring. Save or discard drafts and notes, and close open sheets."
            return
        }
        library.restoring = true
        library.notify()
        for model in models {
            model.contentGeneration += 1
            model.refreshGeneration += 1
            model.sequenceSearchTask?.cancel()
        }
        defer {
            library.restoring = false
            library.notify()
            for model in models { model.scheduleLibraryChanges(); model.flushPendingOpens() }
            library.windows?.flushPendingFiles()
        }
        do {
            let safety = try await repository.restore(from: url)
            let states = models.map { $0.workspaceReady ? $0.workspaceState : $0.initialWorkspace }
            library.invalidateCatalog()
            library.libraryUndo.removeAll()
            for model in models { model.resetAfterRestore() }
            for (model, state) in zip(models, states) { await model.reloadAfterRestore(state, from: repository) }
            refreshBackupStatus()
            saveWorkspace()
            message = "Restored repository. Safety backup: \(safety.lastPathComponent)"
        } catch {
            self.error = error.localizedDescription
            for model in models { await model.refresh() }
        }
    }

    func releaseClosedWindow() {
        libraryChangeTask?.cancel()
        pendingLibraryChange = nil
        sequenceSearchTask?.cancel()
        resetAfterRestore()
        scratchTabs = [:]
    }

    private func resetAfterRestore() {
        workspaceReady = false
        pendingLibraryChange = nil
        resetExchangeState()
        canvasGeneration += 1
        restrictionResults = [:]; restrictionChecksums = [:]
        annotationUndo = nil; annotationEditor = nil; orfAnnotation = nil
        endDNAEditing(); dnaReview = nil; topologyChange = nil; featurePaste = nil
        duplicateRequest = nil; pasteSequence = nil; scratchDetails = nil
        recordHistory = nil; bulkRename = nil; cancelLibraryAnnotation()
        recordNotesDrafts = [:]
        findPrefills = [:]; enzymeSelections = [:]; inspectionStates = [:]; viewModes = [:]
        for task in motifTasks.values { task.cancel() }; motifTasks = [:]; nucleotideCache = [:]; gcPrefixes = [:]
        for task in compositionTasks.values { task.cancel() }; compositionTasks = [:]; compositionTracks = [:]
        discardORFs()
        backStack = []; forwardStack = []; previewID = nil
        tabs = []; activeID = nil; selection = []; search = ""; globalSearch = false
    }

    private func reloadAfterRestore(_ state: WorkspaceState, from repository: Repository) async {
        do { applyWorkspace(try await repository.recoverWorkspace(state)) }
        catch { self.error = error.localizedDescription; tabs = keepingScratchTabs([]) }
        await refresh()
        workspaceReady = true
    }

    func recoverFromBackup(_ url: URL) async {
        guard recoveryError != nil, !busy, !library.restoring, !library.terminating else { return }
        library.restoring = true
        library.notify()
        defer {
            library.restoring = false
            library.notify()
            for model in library.workspaces { model.flushPendingOpens() }
            library.windows?.flushPendingFiles()
        }
        do {
            let evidence = try await library.recoverUnopened(from: url)
            for model in library.workspaces {
                model.resetExchangeState()
                model.error = nil
                await model.start()
            }
            message = evidence.map { "Restored repository. Damaged files preserved in \($0.path)" } ?? "Restored repository. The active database was missing."
        } catch { /* The session publishes the recovery failure. */ }
    }

    func exportFASTA(_ ids: [String], to url: URL) async {
        guard let repository, exportAllowed("Export FASTA", saving: true) else { return }
        busy = true
        defer { busy = false }
        do {
            let bytes = try await repository.fasta(ids: ids)
            let protected = libraryDirectory
            try await Task.detached(priority: .userInitiated) { try SafeExport.write(bytes, to: url, protecting: protected) }.value
            message = "Exported \(ids.count) sequence\(ids.count == 1 ? "" : "s")"
        } catch { self.error = error.localizedDescription }
    }

    func exportOriginal(_ id: String, to url: URL) async {
        guard let repository, exportAllowed("Export Original Source", saving: true) else { return }
        busy = true
        defer { busy = false }
        do {
            let source = try await repository.originalSource(recordID: id)
            let protected = libraryDirectory
            try await Task.detached(priority: .userInitiated) { try SafeExport.write(source.bytes, to: url, protecting: protected) }.value
            message = "Exported original source: \(source.filename)"
        } catch { self.error = error.localizedDescription }
    }
}
