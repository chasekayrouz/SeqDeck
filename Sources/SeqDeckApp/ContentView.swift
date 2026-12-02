import SwiftUI
import SeqDeckCore

struct ContentView: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @State private var showFolder = false
    @State private var folderName = ""
    @FocusState private var searchFocused: Bool
    @State private var expandedFolders = Set<String>()
    // Pane sizes and display options are presentation preferences, never repository data.
    @AppStorage("browserHeight") private var browserHeight = 250.0
    @AppStorage("inspectorWidth") private var inspectorWidth = 290.0
    @AppStorage("digestsWidth") private var digestsWidth = 300.0
    @AppStorage("libraryColumns") private var columnData = Data()
    @AppStorage(DisplayPreference.lowercase) private var lowercase = false
    @AppStorage(DisplayPreference.baseColors) private var baseColors = BaseColorMode.none
    @AppStorage(DisplayPreference.threeLetter) private var threeLetter = false
    @AppStorage(ViewSetting.showComplement) private var showComplement = true
    @AppStorage(ViewSetting.showTranslations) private var showTranslations = true
    @AppStorage(ViewSetting.showFeatures) private var showFeatures = true
    @AppStorage(ViewSetting.showRuler) private var showRuler = true
    @AppStorage(ViewSetting.hiddenTypes) private var hiddenTypes = ViewSetting.defaultHiddenTypes
    @AppStorage(ViewSetting.zoom) private var zoom = 1.0
    @AppStorage(ViewSetting.mapLabelSize) private var mapLabelSize = MapLabelSize.medium
    @AppStorage(ViewSetting.mapHiddenLabelTypes) private var mapHiddenLabelTypes = ""
    @AppStorage(ViewSetting.plasmidLabels) private var plasmidLabels = PlasmidLabelPlacement.automatic
    @AppStorage(ViewSetting.showGC) private var showGC = false
    @AppStorage(ViewSetting.showRepeats) private var showRepeats = false
    @AppStorage(ViewSetting.gcWindow) private var gcWindow = 0
    @AppStorage(ViewSetting.splitRatio) private var splitRatio = 0.42
    @AppStorage(ViewSetting.featureTableHeight) private var featureTableHeight = 210.0
    @AppStorage(FeatureTypeColors.key) private var featureTypeColors = ""
    @AppStorage(ViewSetting.showORFs) private var showORFs = false
    @AppStorage(ViewSetting.orfMinimum) private var orfMinimum = ORFFinder.defaultMinimum
    @AppStorage(ViewSetting.orfTable) private var orfTable = 1
    @AppStorage(ViewSetting.frameTranslation) private var frameTranslation = FrameTranslationMode.none
    @State private var detailSize = CGSize(width: 1000, height: 700)
    /// The canvas keeps at least this much room; panes shrink (to their minimums) first.
    private let minimumCanvasWidth = 330.0, minimumWorkspaceHeight = 360.0
    private var browserLimit: Double { max(130, Double(detailSize.height) - minimumWorkspaceHeight) }
    private var shownBrowserHeight: Double { min(browserHeight, browserLimit) }
    /// The split view needs room for both a map and bases before side panels take space.
    private var panelBudget: Double { max(0, Double(detailSize.width) - (model.activeViewMode == .split ? 620 : minimumCanvasWidth)) }
    private var shownDigestsWidth: Double {
        let inspector = model.inspectorVisible ? 200.0 : 0
        return max(240, min(digestsWidth, panelBudget - inspector))
    }
    private var shownInspectorWidth: Double {
        let digests = model.digestsVisible && !model.comparisonVisible ? shownDigestsWidth : 0
        return max(200, min(inspectorWidth, panelBudget - digests))
    }
    private var displayOptions: SequenceDisplayOptions {
        SequenceDisplayOptions(lowercase: lowercase, baseColors: baseColors, threeLetter: threeLetter, showComplement: showComplement,
                               showTranslations: showTranslations, showRuler: showRuler, zoom: zoom, featureColors: featureTypeColors)
    }
    private var mapOptions: MapDisplayOptions {
        MapDisplayOptions(labelSize: mapLabelSize, hiddenLabelTypes: ViewSetting.types(mapHiddenLabelTypes), placement: plasmidLabels,
                          showGC: showGC, showRepeats: showRepeats, gcWindow: gcWindow, featureColors: featureTypeColors)
    }
    private func hiddenFeatures(_ record: DNARecord) -> Set<String> {
        model.hiddenFeatureIDs(for: record, hiddenTypes: ViewSetting.types(hiddenTypes), showFeatures: showFeatures)
    }
    private var columnCustomization: Binding<TableColumnCustomization<RecordSummary>> {
        Binding(get: { (try? JSONDecoder().decode(TableColumnCustomization<RecordSummary>.self, from: columnData)) ?? TableColumnCustomization() },
                set: { columnData = (try? JSONEncoder().encode($0)) ?? Data() })
    }

    private var navigation: some View {
        NavigationSplitView {
            List(selection: $model.location) {
                // Tag each row last: a `.badge` after `.tag` hides the tag from List selection.
                // `scripts/sidebar-acceptance.sh` clicks every kind of sidebar row.
                Section("LIBRARY") {
                    Label("All Sequences", systemImage: "square.stack.3d.up").badge(model.folderCounts.total)
                        .contextMenu { Button("Export Library…") { model.promptLibraryExport(folderID: nil) }.disabled(!model.canMutate) }
                        .tag("all")
                    Label("Favorites", systemImage: "star").badge(model.favoriteCount)
                        .onDrop(of: [.utf8PlainText, .fileURL], isTargeted: nil) { model.handleFavoriteDrop($0) }
                        .tag("favorites")
                    Label("Repository Root", systemImage: "tray").badge(model.folderCounts.root)
                        .onDrop(of: [.utf8PlainText, .fileURL], isTargeted: nil) { model.handleDrop($0, on: .folder(nil)) }
                        .tag("root")
                    Label("Scratchpad", systemImage: "scribble.variable").badge(model.folderCounts.scratch)
                        .help("Disposable sequences: real, versioned records that All Sequences and search leave out")
                        .contextMenu { ScratchpadMenuItems(model: model) }
                        .onDrop(of: [.fileURL], isTargeted: nil) { model.handleDrop($0, on: .scratchpad) }
                        .tag(AppModel.scratchpadLocation)
                    Label("Trash", systemImage: "trash").badge(model.folderCounts.trash)
                        .onDrop(of: [.utf8PlainText, .fileURL], isTargeted: nil) { model.handleDrop($0, on: .trash) }
                        .tag("trash")
                }
                Section("FOLDERS") {
                    folderRows(parent: nil)
                }
            }
            .listStyle(.sidebar).disabled(model.busy || model.quitBackupRunning)
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Button { folderName = ""; showFolder = true } label: { Label("New Folder", systemImage: "folder.badge.plus") }
                        .buttonStyle(.plain).keyboardShortcut("n", modifiers: [.command, .shift]).disabled(!model.canMutate || model.inTrash)
                    Spacer()
                    BackupStatusBadge(model: model)
                }.padding(12)
            }
            .navigationSplitViewColumnWidth(min: 175, ideal: 205, max: 300)
        } detail: {
            VStack(spacing: 0) {
                UpdateBanner(unobstructed: !showFolder && model.error == nil && !model.library.restoring && !model.library.terminating
                             && model.importReview == nil && !model.importPresentationBlocked)
                repositoryDetail
            }
        }
        .navigationTitle(model.active?.summary.name ?? "SeqDeck")
        .navigationSubtitle(model.active.map { model.placementPath($0.summary) } ?? "")

        .toolbar { repositoryToolbar }
    }

    private var repositoryDetail: some View {
        VStack(spacing: 0) {
            if model.browserVisible {
                browser.frame(height: shownBrowserHeight)
                PaneDivider(orientation: .horizontal, size: $browserHeight, range: 130...browserLimit, growsTowardStart: false)
            }
            workspace.disabled(model.busy || model.quitBackupRunning)
            Divider()
            status.padding(.horizontal, 12).frame(height: 30)
        }.background(Color(nsColor: .windowBackgroundColor))
        .background(GeometryReader { geometry in
            Color.clear.onAppear { detailSize = geometry.size }.onChange(of: geometry.size) { _, size in detailSize = size }
        })
    }

    @ToolbarContentBuilder private var repositoryToolbar: some ToolbarContent {
            ToolbarItem(placement: .navigation) {
                HStack(spacing: 2) {
                    Button { model.goBack() } label: { Image(systemName: "chevron.left") }.disabled(model.backStack.isEmpty).help("Back (⌘[)")
                    Button { model.goForward() } label: { Image(systemName: "chevron.right") }.disabled(model.forwardStack.isEmpty).help("Forward (⌘])")
                }
            }
            ToolbarItem {
                HStack(spacing: 6) {
                    LibrarySearchScopeMenu(model: model)
                    TextField(model.searchPlaceholder, text: $model.search)
                        .textFieldStyle(.plain).frame(width: 235).focused($searchFocused)
                        .font(model.searchScope == .sequence ? .system(.body, design: .monospaced) : .body)
                        .onExitCommand { model.search = ""; searchFocused = false }
                    if !model.search.isEmpty {
                        Button { model.search = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                    }
                }.padding(6).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            }
            ToolbarItem {
                Button { model.importFiles() } label: { Label("Import Sequences", systemImage: "square.and.arrow.down") }
                    .help("Import FASTA, GenBank or SnapGene files (⌘I)").disabled(!model.canMutate || model.inTrash)
            }
            ToolbarItem {
                Button { model.browserVisible.toggle() } label: { Label("Repository Browser", systemImage: "rectangle.topthird.inset.filled") }
                    .help("Show or hide repository browser (⌥⌘B)")
            }
            ToolbarItem {
                Button { model.inspectorVisible.toggle() } label: { Label("Inspector", systemImage: "sidebar.right") }
            }
        }

    private var lifecycle: some View {
        navigation
        .task {
            #if DEBUG
            if model.library.windows?.primary === model { await model.runSmokeTestIfRequested() }
            #endif
        }
        .task(id: model.libraryRefreshKey) {
            model.sequenceSearchTask?.cancel()
            if model.sequenceSearchRunning { model.sequenceSearchRunning = false }
            if !model.search.isEmpty { try? await Task.sleep(for: .milliseconds(model.searchScope == .sequence ? 250 : 120)) }
            guard !Task.isCancelled else { return }
            await model.refresh()
        }
    }

    private var observedNavigation: some View {
        lifecycle
        .onChange(of: model.searchFocusRequest) { _, _ in
            searchFocused = true
            DispatchQueue.main.async {
                // A native canvas may have taken focus without updating SwiftUI's toolbar FocusState.
                func fields(_ view: NSView) -> [NSTextField] {
                    (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields)
                }
                if let window = model.nativeWindow ?? NSApp.keyWindow, let frame = window.contentView?.superview,
                   let field = fields(frame).first(where: { $0.isEditable && ($0.placeholderString?.hasPrefix("Search") ?? false) }) {
                    window.makeFirstResponder(field)
                }
                if let field = (model.nativeWindow ?? NSApp.keyWindow)?.firstResponder as? NSTextView, field.isFieldEditor { field.selectAll(nil) }
            }
        }
        .onChange(of: model.location) { _, _ in expandSelectedAncestors() }
        .onChange(of: model.folders) { _, _ in expandSelectedAncestors() }
        .onChange(of: model.globalSearch) { _, _ in model.selection = [] }
        .sheet(item: $model.annotationEditor) { request in AnnotationEditor(model:model,request:request) }
        .sheet(item: $model.orfAnnotation) { request in ORFAnnotationSheet(model: model, request: request) }
        .sheet(item: $model.moveRequest) { request in MoveSheet(model: model, request: request) }
        .sheet(item: $model.bulkRename) { request in BulkRenameSheet(model: model, request: request) }
        .onChange(of: model.activeID) { _, _ in model.prefillFindFromLibrarySearch() }
        .sheet(isPresented: $model.goToVisible) { GoToSheet(model: model) }
        .sheet(isPresented: $model.quickOpenVisible) { QuickOpenSheet(model: model) }
        .sheet(item: $model.imageExportProgress) { ImageExportProgressSheet(model: model, progress: $0) }
        .onDrop(of: [.fileURL], isTargeted: nil) { model.handleDrop($0, on: .currentLocation) }
        .onChange(of: model.selection) { _, ids in
            if ids.count == 1, let id = ids.first { Task { await model.open(id, preview: true) } }
        }
        .modifier(RecordPanelSheets(model: model))
        .modifier(DNAOperationSheets(model: model))
        .modifier(ImportAndBackupSheets(model: model))
        .onChange(of: model.importPresentationBlocked) { _, blocked in if !blocked { model.flushPendingOpens() } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { _ in
            DispatchQueue.main.async { model.flushPendingOpens() }
        }
        .modifier(LibraryExportSheets(model: model))
        .modifier(FeaturePastePresenter(model: model))
        .modifier(RecordCreationSheets(model: model))
        .modifier(BundleExchangeSheets(model: model))
    }

    var body: some View {
        Group {
            if model.initialWorkspaceLoaded { observedNavigation }
            else if model.recoveryError != nil && !model.library.terminating { recoveryMode }
            else if case let .awaitingUpgrade(from, to) = model.library.openState, !model.library.terminating {
                let version = SeqDeckLauncher.version
                startupDecision("Upgrade this library for SeqDeck \(version)?",
                                "This library is in format \(from). SeqDeck \(version) uses format \(to). SeqDeck first saves a complete backup in the library’s Backups folder. After the upgrade, versions of SeqDeck made for an older library format can’t open this library.\n\nQuit every other copy of SeqDeck before you continue.",
                                action: "Upgrade Library", approval: .approved(from: from))
            } else if case .libraryChanged = model.library.openState, !model.library.terminating {
                startupDecision("Check this library again.", LibraryOpenError.libraryChanged.localizedDescription, action: "Try Again", approval: .refuse)
            } else if case .inUse(let message) = model.library.openState, !model.library.terminating {
                startupDecision("Another program is using this library.", message, action: "Try Again", approval: .refuse)
            } else { loadingRepository }
        }
        .alert("New Folder", isPresented: $showFolder) {
            TextField("Folder name", text: $folderName)
            Button("Create") { Task { await model.createFolder(folderName) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(model.folderID == nil ? "Create a folder at the repository root." : "Create a subfolder in \(model.locationName).")
        }
        .alert("SeqDeck could not complete the operation", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
    }

    private func startupDecision(_ title: String, _ message: String, action: String, approval: LibraryUpgrade) -> some View {
        VStack(spacing: 16) {
            Text(title).font(.title2.weight(.semibold))
            Text(message).multilineTextAlignment(.center).frame(maxWidth: 460)
            HStack {
                Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut(.cancelAction)
                Button(action) { Task { await model.library.continueOpening(approval) } }
            }
        }
        .padding(36).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var loadingRepository: some View {
        VStack(spacing: 16) {
            ProgressView()
            Text(model.library.terminating ? "Finishing Before Quit" : "Opening SeqDeck Library")
                .font(.title2.weight(.semibold))
            Text(model.library.terminating
                 ? "SeqDeck is finishing library startup and checking your backup preference before quitting."
                 : "SeqDeck is checking your library. Large libraries can take a while.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            Button("Quit SeqDeck") { NSApp.terminate(nil) }.disabled(model.library.terminating)
        }
        .padding(36).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var recoveryMode: some View {
        VStack(spacing: 16) {
            Image(systemName: "externaldrive.badge.exclamationmark").font(.system(size: 42)).foregroundStyle(.orange)
            Text("Repository Recovery").font(.title2.weight(.semibold))
            Text("SeqDeck could not open its local repository.").font(.headline)
            Text(model.recoveryError ?? "Unknown repository error")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).textSelection(.enabled)
                .frame(maxWidth: 550)
            if model.library.restoring { ProgressView("Restoring Library…") }
            HStack {
                Button("Restore from Backup…") { model.promptRestore() }.disabled(model.busy || model.library.restoring || model.quitBackupRunning)
                Button("Quit SeqDeck") { NSApp.terminate(nil) }.disabled(model.library.restoring)
            }
        }
        .padding(36).frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            #if DEBUG
            if model.library.windows?.primary === model { await model.runRecoverySmokeTestIfRequested() }
            #endif
        }
    }

    private func folderRows(parent: String?) -> AnyView {
        AnyView(ForEach(model.folders.filter { $0.parentID == parent }) { folder in
            if model.folders.contains(where: { $0.parentID == folder.id }) {
                DisclosureGroup(isExpanded: Binding(get: { expandedFolders.contains(folder.id) }, set: { value in
                    if value { expandedFolders.insert(folder.id) } else { expandedFolders.remove(folder.id) }
                })) {
                    folderRows(parent: folder.id)
                } label: { folderLabel(folder) }.tag(folder.id).contextMenu { folderMenu(folder) }
            } else {
                folderLabel(folder).tag(folder.id).contextMenu { folderMenu(folder) }
            }
        })
    }

    /// Folder rows accept dropped records, folders and files, and can be dragged themselves.
    /// The list's own drag source (`itemProvider`, as in the record table) keeps a click on the
    /// name or icon selecting the row; `.onDrag` took the mouse-down, so only the row's
    /// trailing edge selected it.
    private func folderLabel(_ folder: Folder) -> some View {
        Label(model.folderLabel(folder), systemImage: "folder")
            .badge(model.folderCounts.folders[folder.id] ?? 0)
            .itemProvider { LibraryPayload.provider(LibraryPayload.folder, folder.id) }
            .onDrop(of: [.utf8PlainText, .fileURL], isTargeted: nil) { model.handleDrop($0, on: .folder(folder.id)) }
    }

    private func expandSelectedAncestors() {
        var current = model.folders.first { $0.id == model.location }?.parentID
        var visited = Set<String>()
        while let id = current, visited.insert(id).inserted {
            expandedFolders.insert(id)
            current = model.folders.first { $0.id == id }?.parentID
        }
    }

    @ViewBuilder private func folderMenu(_ folder: Folder) -> some View {
        Button("New Subfolder…") { model.promptNewFolder(parentID: folder.id) }.disabled(!model.canMutate)
        Divider()
        Button("Rename…") { model.promptRenameFolder(folder.id) }.disabled(!model.canMutate)
        Button("Move Folder…") { model.moveRequest = MoveRequest(target: .folder(folder.id), title: "Move ‘\(folder.name)’") }.disabled(!model.canMutate)
        Button("Export Folder…") { model.promptLibraryExport(folderID: folder.id) }.disabled(!model.canMutate)
        Button("Export Folder as SeqDeck Bundle…") { model.promptBundleFolderExport(folder) }
            .disabled(!model.canExportBundleFolder(folder.id))
        Divider()
        Button("Delete Empty Folder…") { model.promptDeleteFolder(folder.id) }.disabled(!model.canMutate)
    }

    private var browser: some View {
        VStack(spacing: 0) {
            HStack {
                Text(model.resultLocationName).font(.system(size: 12, weight: .semibold)).lineLimit(1).help(model.locationName)
                Text("\(model.records.count) sequences").font(.system(size: 11)).foregroundStyle(.secondary)
                Picker("Search scope", selection: $model.globalSearch) {
                    Text("This Location").tag(false)
                    Text("All Sequences").tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 205).controlSize(.small)
                LibraryFilterControls(model: model)
                Spacer()
                if !model.selection.isEmpty { Text("\(model.selection.count) selected").font(.caption).foregroundStyle(.secondary) }
                ScratchpadHeaderButtons(model: model)
                Button("Move…") { model.moveRequest = MoveRequest(target: .records(Array(model.selection)), title: "Move \(model.selection.count) sequences") }
                    .controlSize(.small).disabled(model.selection.isEmpty || !model.canMutate)
                Button { model.promptTrash(Array(model.selection)) } label: {
                    Label(model.inTrash ? "Restore" : "Trash", systemImage: model.inTrash ? "arrow.uturn.backward" : "trash")
                }.controlSize(.small).disabled(model.selection.isEmpty || !model.canMutate)
            }.padding(.horizontal, 12).frame(height: 34)
            if LibraryStatusRow.visible(model) { LibraryStatusRow(model: model) }
            Table(of: RecordSummary.self, selection: $model.selection, sortOrder: $model.recordSort, columnCustomization: columnCustomization) {
                TableColumn("Sequence", value: \.name, comparator: .localizedStandard) { record in
                    HStack(spacing: 7) {
                        FavoriteStar(on: model.favorites.contains(record.id)) { model.toggleFavorites([record.id]) }
                        Image(systemName: record.topology == .circular ? "circle.dashed" : "line.3.horizontal").foregroundStyle(.teal)
                        Text(record.name).lineLimit(1)
                        if let hits = model.sequenceMatches[record.id] { Spacer(minLength: 4); SequenceHitBadge(hits: hits) }
                    }.help(record.name)
                }.width(min: 150, ideal: 300).customizationID("name").disabledCustomizationBehavior(.visibility)
                TableColumn("Length", value: \.length) { record in Text("\(record.length.formatted()) bp").monospacedDigit().foregroundStyle(.secondary) }
                    .width(min: 70, ideal: 95).customizationID("length")
                TableColumn("Topology", value: \.topologySortKey) { record in
                    Text(record.topology == .unknown ? "Unknown" : record.topology.rawValue.capitalized).foregroundStyle(.secondary)
                }.width(min: 70, ideal: 85).customizationID("topology").defaultVisibility(.hidden)
                TableColumn("Features", value: \.featureCount) { record in Text(record.featureCount.formatted()).monospacedDigit().foregroundStyle(.secondary) }
                    .width(min: 60, ideal: 70).customizationID("features").defaultVisibility(.hidden)
                TableColumn(model.inTrash ? "Original Folder" : "Folder", value: \.folderPath, comparator: .localizedStandard) { record in
                    Text(model.placementPath(record)).foregroundStyle(.secondary).lineLimit(1)
                        .help(model.placementPath(record))
                }.width(min: 120, ideal: 210).customizationID("folder")
                TableColumn("Source", value: \.sourceName, comparator: .localizedStandard) { record in Text(record.sourceName).foregroundStyle(.secondary).lineLimit(1).help(record.sourceName) }
                    .width(min: 100, ideal: 190).customizationID("source")
                TableColumn("Imported", value: \.importedAt) { record in Text(DisplayDate.short(record.importedAt)).foregroundStyle(.secondary) }
                    .width(min: 110, ideal: 150).customizationID("imported").defaultVisibility(.hidden)
                TableColumn("Modified", value: \.modifiedAt) { record in Text(DisplayDate.short(record.modifiedAt)).foregroundStyle(.secondary) }
                    .width(min: 110, ideal: 150).customizationID("modified").defaultVisibility(.hidden)
                TableColumn("Definition", value: \.definition, comparator: .localizedStandard) { record in Text(record.definition).foregroundStyle(.secondary).lineLimit(1).help(record.definition) }
                    .width(min: 120, ideal: 240).customizationID("definition").defaultVisibility(.hidden)
                TableColumn("Deleted", value: \.deletedSortKey) { record in Text(record.deletedAt.map(DisplayDate.short) ?? "").foregroundStyle(.secondary) }
                    .width(min: 110, ideal: 150).customizationID("deleted").defaultVisibility(.hidden)
            } rows: {
                ForEach(model.records) { record in
                    TableRow(record).itemProvider { LibraryPayload.provider(LibraryPayload.record, record.id) }
                }
            }
            .onChange(of: model.inTrash, initial: true) { _, trash in
                var customization = columnCustomization.wrappedValue
                customization[visibility: "deleted"] = trash ? .visible : .hidden
                columnCustomization.wrappedValue = customization
            }
            .contextMenu(forSelectionType: String.self) { ids in
                Button("Open in Tabs") { model.open(ids: ids) }.disabled(ids.isEmpty)
                Button("Open in New Window") { if let id = ids.first { openRecordWindow(id) } }
                    .disabled(ids.count != 1 || model.library.restoring || model.quitBackupRunning)
                Button("Rename…") { if let id = ids.first { model.promptRenameRecord(id) } }.disabled(ids.count != 1 || !model.canMutate)
                Button("Bulk Rename…") { model.promptBulkRename(ids) }.disabled(ids.isEmpty || !model.canMutate)
                RecordCopyMenuItems(model: model, ids: ids)
                Button(!ids.isEmpty && ids.isSubset(of: model.favorites) ? "Remove from Favorites" : "Add to Favorites") { model.toggleFavorites(ids) }.disabled(ids.isEmpty)
                Button("Move to Folder…") { model.moveRequest = MoveRequest(target: .records(Array(ids)), title: "Move \(ids.count) sequences") }.disabled(ids.isEmpty || !model.canMutate)
                Button("Export Sequences…") { model.promptSequencesExport(Array(ids)) }.disabled(ids.isEmpty || model.exportBlocker != nil)
                Button("Export as SeqDeck Bundle…") { model.promptBundleExport(ids) }.disabled(!model.canExportBundle(ids))
                if ids.count == 1, let id = ids.first {
                    Button("Export GenBank…") { model.promptGenBankExport(id) }.disabled(model.exportBlocker != nil)
                    Button("Export Original Source…") { model.promptOriginalExport(id) }.disabled(model.exportBlocker != nil)
                }
                Button("New Folder with Selection…") { model.promptNewFolder(parentID: model.importDestination, moving: model.records.filter { ids.contains($0.id) }.map(\.id)) }
                    .disabled(ids.isEmpty || !model.canMutate || model.inTrash)
                if ids.count == 1, let record = model.records.first(where: { ids.contains($0.id) }) {
                    Button("Show Containing Folder") { model.globalSearch = false; model.search = ""; model.location = record.isScratch ? AppModel.scratchpadLocation : (record.folderID ?? "root") }
                }
                Divider()
                Button(model.inTrash ? "Restore" : "Move to Trash…") { model.promptTrash(Array(ids)) }.disabled(ids.isEmpty || !model.canMutate)
            } primaryAction: { ids in
                if (NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags).contains(.option), ids.count == 1, let id = ids.first { openRecordWindow(id) }
                else { model.open(ids: ids) }
            }
            .onDeleteCommand { if !model.inTrash { model.promptTrash(Array(model.selection)) } }
            .onKeyPress(.return) { model.openSelected(); return .handled }
            .onKeyPress(.space) { model.toggleQuickLook(); return .handled }
            .popover(item: Binding(get: { model.quickLookID.map(QuickLookItem.init) }, set: { model.quickLookID = $0?.id }), arrowEdge: .bottom) { item in
                QuickLookCard(model: model, id: item.id)
            }
            .overlay {
                if model.records.isEmpty { LibraryEmptyState(model: model) }
            }
        }
    }

    private var workspace: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(model.tabs) { record in
                        HStack(spacing: 8) {
                            if model.isScratchTab(record.id) { Image(systemName: "square.dashed").foregroundStyle(.orange).help("Unsaved scratch tab") }
                            Button { model.activeID = record.id } label: {
                                Text(record.summary.name).italic(model.previewID == record.id).lineLimit(1).frame(maxWidth: 200)
                            }.buttonStyle(.plain)
                            .simultaneousGesture(TapGesture(count: 2).onEnded {
                                if (NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags).contains(.option) { openRecordWindow(record.id) }
                                else if model.previewID == record.id { model.previewID = nil }
                            })
                            .help(record.summary.name + "\n" + model.placementPath(record.summary))
                            Button { model.requestClose(record.id) } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)) }
                                .buttonStyle(.plain).help("Close tab")
                        }
                        .contextMenu {
                            Button("Open in New Window") { openRecordWindow(record.id) }
                                .disabled(model.isScratchTab(record.id) || model.library.restoring || model.quitBackupRunning)
                            Divider()
                            Button("Close Tab") { model.requestClose(record.id) }
                            Button("Close Other Tabs") { model.requestCloseTabs(model.tabs.map(\.id).filter { $0 != record.id }) }
                            Button("Close All Tabs") { model.requestCloseTabs(model.tabs.map(\.id)) }
                            Divider()
                            TabRecordMenuItems(model: model, record: record)
                            Button("Record History…") { model.showRecordHistory(record.id) }.disabled(model.busy || model.quitBackupRunning || model.isScratchTab(record.id))
                        }
                        .padding(.horizontal, 12).frame(height: 34)
                        .background(model.activeID == record.id ? Color.accentColor.opacity(0.10) : Color.clear)
                        .onDrag { LibraryPayload.provider(LibraryPayload.tab, record.id) }
                        .onDrop(of: [.utf8PlainText], isTargeted: nil) { providers in
                            guard let provider = providers.first else { return false }
                            _ = provider.loadObject(ofClass: NSString.self) { object, _ in
                                guard let text = object as? String, text.hasPrefix(LibraryPayload.tab) else { return }
                                let id = String(text.dropFirst(LibraryPayload.tab.count))
                                Task { @MainActor in model.moveTab(id, before: record.id) }
                            }
                            return true
                        }
                        .overlay(alignment: .bottom) { if model.activeID == record.id { Rectangle().fill(Color.accentColor).frame(height: 2) } }
                        Divider().frame(height: 20)
                    }
                }
            }.frame(height: 35).background(.bar)
            Divider()
            if let record = model.active {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        // Full labels when the canvas is wide; icon controls when narrow.
                        Group {
                            if let draft = model.activeDNADraft { DNADraftBanner(model: model, draft: draft) } else {
                                ViewThatFits(in: .horizontal) {
                                    workspaceToolbar(record, compact: false)
                                    workspaceToolbar(record, compact: true)
                                }.padding(.horizontal, 10)
                            }
                        }.frame(height: 38)
                        .popover(isPresented: Binding(get: { model.orfListVisible && showORFs }, set: { model.orfListVisible = $0 }), arrowEdge: .bottom) { ORFListView(model: model, record: record) }
                        Divider()
                        if model.isScratchTab(record.id) { ScratchTabBar(model: model, record: record); Divider() }
                        if model.motifState.visible && model.activeDNADraft == nil { MotifSearchBar(model: model); Divider() }
                        if let draft = model.activeDNADraft {
                            DNADraftWorkspace(model: model, draft: draft, options: displayOptions, hidden: hiddenFeatures(record))
                        } else if model.comparisonVisible, let session = model.comparisons[record.id] {
                            ComparisonWorkspace(session: session, scope: ChangeScope(record: record, selection: model.sequenceSelection), locked: model.sheetsLocked).id(record.id)
                        } else if model.digestWorkspace {
                            DigestWorkspaceView(model: model)
                        } else {
                            VStack(spacing: 0) {
                                switch model.activeViewMode {
                                case .sequence: sequenceCanvas(record)
                                case .split: splitView(record)
                                default: mapView(record, mode: model.activeViewMode).id(record.id + model.activeViewMode.rawValue + String(model.canvasGeneration))
                                }
                                if model.featureTableVisible {
                                    PaneDivider(orientation: .horizontal, size: $featureTableHeight, range: 110...max(110, Double(detailSize.height) * 0.6), growsTowardStart: true)
                                    FeatureTablePanel(model: model, record: record, hidden: hiddenFeatures(record)).frame(height: min(featureTableHeight, max(110, Double(detailSize.height) * 0.6)))
                                }
                            }
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    if model.digestsVisible && !model.comparisonVisible {
                        PaneDivider(orientation: .vertical, size: $digestsWidth, range: 240...max(240, min(520, panelBudget - (model.inspectorVisible ? 200 : 0))))
                        DigestsPanel(model: model).frame(width: shownDigestsWidth)
                    }
                    if model.inspectorVisible && !model.comparisonVisible {
                        PaneDivider(orientation: .vertical, size: $inspectorWidth, range: 200...max(200, min(560, panelBudget - (model.digestsVisible ? shownDigestsWidth : 0))))
                        inspector(record).frame(width: shownInspectorWidth)
                    }
                }
                // The generation re-requests after a backup restore discards every result; otherwise the cache answers.
                .task(id: showORFs ? record.id + ORFResult.key(record, ORFSettings(minimum: orfMinimum, table: orfTable)) + "|\(model.canvasGeneration)" : "") {
                    if showORFs { model.requestORFs(record, settings: ORFSettings(minimum: orfMinimum, table: orfTable)) }
                }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "text.book.closed").font(.system(size: 30, weight: .light)).foregroundStyle(.tertiary)
                    Text("Select a sequence to inspect").font(.headline).foregroundStyle(.secondary)
                    Text("Your library stays here. Open sequences stay in tabs.").font(.caption).foregroundStyle(.tertiary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder private func workspaceToolbar(_ record: DNARecord, compact: Bool) -> some View {
        HStack(spacing: 8) {
            if model.comparisonVisible {
                Button("Back to Sequence") { model.comparisonVisible = false }.controlSize(.small)
                if !compact { Text("Comparison · temporary").font(.system(size: 12, weight: .semibold)) }
            } else if !model.digestWorkspace {
                Picker("View", selection: Binding(get: { model.activeViewMode }, set: { model.activeViewMode = $0 })) {
                    Text(compact ? "Sequence" : "Sequence Map").tag(SequenceViewMode.sequence)
                    Text(compact ? "Linear" : "Linear Map").tag(SequenceViewMode.linear)
                    if record.topology == .circular { Text(compact ? "Plasmid" : "Plasmid Map").tag(SequenceViewMode.plasmid) }
                    Text(compact ? "Split" : "Map + Sequence").tag(SequenceViewMode.split)
                }.pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.small)
                Button { model.showCuts.toggle() } label: {
                    Image(systemName: model.showCuts ? "line.diagonal" : "line.diagonal.slash")
                }.controlSize(.small).help("Show or hide selected restriction sites")
                BoundaryModeToggle(model: model, record: record, compact: compact)
                DNAEditToggle(model: model, compact: compact)
                if showORFs { ORFToolbarButton(model: model, record: record, compact: compact) }
            } else {
                Label("Digest result", systemImage: "circle.hexagongrid").font(.system(size: 12, weight: .semibold))
            }
            Spacer(minLength: 8)
            Button { model.editAnnotation(create:true) } label: { compact ? AnyView(Image(systemName: "tag")) : AnyView(Text("Annotate…")) }
                .controlSize(.small).help("Annotate selection (⌥⌘N)").disabled(model.annotationRegion == nil || !model.canEditAnnotation(record) || model.comparisonVisible)
            Button { model.showComparison() } label: { compact ? AnyView(Image(systemName: "arrow.left.arrow.right")) : AnyView(Text("Compare Sequences…")) }
                .controlSize(.small).help("Compare sequences (⇧⌘A)")
            Button { model.featureTableVisible.toggle() } label: { Image(systemName: "list.bullet.rectangle") }
                .controlSize(.small).help("Feature table (⌥⌘L)")
            Button { model.digestsVisible.toggle() } label: { Image(systemName: "scissors") }
                .controlSize(.small).help("Digests and restriction enzymes (⌥⌘D)")
        }
    }

    private func sequenceCanvas(_ record: DNARecord, viewport: ViewportState? = nil) -> some View {
        SequenceCanvas(record: record, selection: model.sequenceSelection, motifForward: model.motifForward, motifReverse: model.motifReverse,
            navigationToken: model.navigationToken, focusRequest: model.sequenceFocusRequest,
            options: displayOptions, uniqueEnzymes: model.uniqueEnzymes, hover: model.hover, viewport: viewport,
            hiddenFeatures: hiddenFeatures(record), onAction: { action in guard model.activeID == record.id else { return }; model.perform(action) },
            onBase: { base, extend in guard model.activeID == record.id else { return }; model.chooseBase(base, extending: extend) },
            onFeatureGesture: { id, extend in guard model.activeID == record.id else { return }; model.chooseFeature(id, extending: extend) },
            onCodon: { id, positions in guard model.activeID == record.id else { return }; model.chooseCodon(featureID: id, positions: positions) },
            onCopy: { reverse in guard model.activeID == record.id else { return }; model.copySequence(reverse: reverse) },
            onSearchCommand: { direction in guard model.activeID == record.id, model.motifState.visible else { return }; if direction == 0 { model.dismissMotifSearch() } else { model.cycleMotif(direction) } },
            selectedFeatureID: model.selectedFeatureID, sites: model.visibleSites,
            selectedSite: model.selectedSite, selectedFragment: model.selectedFragment,
            onSelection: { model.selectedBases = $0; model.selectedFragment = nil },
            onFeatureSelection: { model.selectedFeatureID = $0; if $0 != nil { model.inspectorVisible = true } },
            onSiteSelection: { model.selectedSite = $0; model.inspectorVisible = true })
            .directEditing(model.directEditing(for: record))
            .analysisLanes(AnalysisLaneInput(orfs: showORFs ? model.orfResults[record.id] : nil, mode: frameTranslation))
            .id(record.id + record.sha256 + String(model.canvasGeneration))
    }

    /// Benchling-style overview beside the bases: one shared selection, a visible-row
    /// indicator on the map, and map clicks that scroll the sequence.
    private func splitView(_ record: DNARecord) -> some View {
        GeometryReader { geo in
            let map = mapView(record, mode: record.topology == .circular ? .plasmid : .linear, viewport: model.viewport, revealsSequence: true)
                .id(record.id + "split" + String(model.canvasGeneration))
            if geo.size.width >= 620 {
                let mapWidth = max(260, min(geo.size.width - 320, geo.size.width * splitRatio))
                HStack(spacing: 0) {
                    map.frame(width: mapWidth)
                    PaneDivider(orientation: .vertical, size: Binding(get: { splitRatio * geo.size.width }, set: { splitRatio = $0 / max(1, geo.size.width) }),
                                range: 260...max(260, geo.size.width - 320), growsTowardStart: false)
                    sequenceCanvas(record, viewport: model.viewport)
                }
            } else {
                // Narrow windows stack the map above the bases instead of crushing both.
                VStack(spacing: 0) {
                    map.frame(height: max(180, geo.size.height * 0.38))
                    Divider()
                    sequenceCanvas(record, viewport: model.viewport)
                }
            }
        }
    }

    private func openRecordWindow(_ recordID: String) {
        guard let windows = model.library.windows, model.canMutate, !model.isScratchTab(recordID) else { return }
        openWindow(id: RepositoryWindows.scene, value: windows.prepareWindow(recordID: recordID))
    }

    private func mapView(_ record: DNARecord, mode: SequenceViewMode, viewport: ViewportState? = nil, revealsSequence: Bool = false) -> some View {
        let options = mapOptions
        let linear = mode == .linear
        return MoleculeMapView(record: record, mode: mode,
            selectedFeatureID: model.selectedFeatureID, selectedBases: nil,
            selection: model.sequenceSelection, motifCoverage: model.motifCoverage, motifGeneration: model.motifState.generation,
            focusRequest: model.sequenceFocusRequest, navigationToken: model.navigationToken,
            onBase: { base, extend in
                guard model.activeID == record.id else { return }
                model.chooseBase(base, extending: extend, shortest: mode == .plasmid)
                if revealsSequence { model.updateInspection { $0.navigationToken += 1 } }
            },
            onFeatureGesture: { id, extend in
                guard model.activeID == record.id else { return }
                model.chooseFeature(id, extending: extend, shortest: mode == .plasmid, reveal: revealsSequence)
            },
            onRegion: { region in guard model.activeID == record.id else { return }; model.chooseSequence(SequenceSelection(region: region), preservingAnchor: true) },
            onCopy: { reverse in guard model.activeID == record.id else { return }; model.copySequence(reverse: reverse) },
            onSearchCommand: { direction in guard model.activeID == record.id, model.motifState.visible else { return }; if direction == 0 { model.dismissMotifSearch() } else { model.cycleMotif(direction) } },
            selectedFragment: model.selectedFragment, sites: model.visibleSites,
            selectedSite: model.selectedSite, uniqueEnzymes: model.uniqueEnzymes,
            hidden: hiddenFeatures(record), options: options, zoom: linear ? model.inspection.linearZoom : 1,
            gcPrefix: linear && options.showGC ? model.gcPrefix(for: record) : nil,
            composition: linear && options.showRepeats ? model.compositionTracks[record.id] : nil,
            viewport: viewport,
            onEditFeature: { id in model.perform(.editFeature(id)) },
            onAction: { action in guard model.activeID == record.id else { return }; model.perform(action) },
            onExportLayout: { [weak model] map, size in model?.mapExportCanvas = MapExportCanvas(map: map.exportCopy(viewport: size, includeSelection: true), viewport: size) },
            onFeature: { model.selectedFeatureID = $0; model.inspectorVisible = true },
            onSite: { model.selectedSite = $0; model.inspectorVisible = true },
            onInterval: { model.selectedBases = $0; model.selectedFragment = nil })
        .directEditing(model.directEditing(for: record))
        .orfTrack(showORFs ? model.orfResults[record.id] : nil, length: record.summary.length, hover: model.hover)
        .task(id: linear && options.showRepeats ? record.id + record.sha256 : "") { if linear && options.showRepeats { model.requestComposition(record) } }
    }

    private func inspector(_ record: DNARecord) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("RECORD").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                Text(record.summary.name).font(.headline).textSelection(.enabled)
                if let feature = record.features.first(where: { $0.id == model.selectedFeatureID }) {
                    featureInspector(feature, record: record)
                    Divider()
                } else if let selection = model.sequenceSelection {
                    Divider()
                    AnalysisSection(model: model, record: record, selection: selection)
                    Divider()
                }
                if let site = model.selectedSite {
                    Divider()
                    Text(site.enzyme.name).font(.headline)
                    property("Recognition", site.enzyme.recognition)
                    property("Location", "Recognition base \(site.recognitionStart + 1); cut \(site.cutLabel(length: record.summary.length, topology: record.topology))")
                    property("Cleavage", site.enzyme.cleavagePattern)
                    let overhang = site.overhangSequence(model.sequenceBytes, topology: record.topology)
                    property("Ends", site.overhang.label + (overhang.isEmpty ? "" : " · 5′-\(overhang)-3′"))
                    property("Sites on this sequence", "\(model.activeRestrictionResults[site.enzyme.name]?.count ?? 0)")
                    Divider()
                }
                property("Length", "\(record.summary.length.formatted()) bp")
                property("GC content", String(format: "%.1f%%", record.gcPercent))
                property("Topology", record.topology.rawValue.capitalized)
                if let metadata = record.metadata {
                    if !metadata.definition.isEmpty { property("Definition", metadata.definition) }
                    let accession = [metadata.accession, metadata.version].filter { !$0.isEmpty }
                    if !accession.isEmpty { property(accession.count == 2 ? "Accession / version" : "Accession", accession.joined(separator: " / ")) }
                }
                if !record.features.isEmpty {
                    Menu("Features · \(record.features.count)") {
                        ForEach(record.features) { feature in
                            Button(feature.displayLabel + " · " + feature.type) { model.chooseFeature(feature.id, reveal: true) }
                        }
                    }.menuStyle(.borderlessButton)
                }
                if model.isScratchTab(record.id) { ScratchTabInspectorNote(model: model, record: record) } else {
                    RecordNotesSection(model: model, record: record).id(record.id)
                    property(record.summary.isScratch ? "Location" : "Folder", model.placementPath(record.summary))
                    property("Source", record.summary.sourceName)
                    property("Imported", record.summary.importedAt)
                    property("Integrity", "SHA-256 verified on open")
                    property("Record ID", record.id)
                    if record.summary.deletedAt != nil { Label("In Trash", systemImage: "trash").foregroundStyle(.orange) }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
        }.background(.background.secondary)
    }

    private func featureInspector(_ feature: SequenceFeature, record: DNARecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Text(feature.displayLabel).font(.headline)
            HStack {
                Button("Edit…") { model.editAnnotation() }
                Button("Delete") { model.deleteSelectedAnnotation() }
            }.controlSize(.small).disabled(!model.canEditAnnotation(record))
            property("Feature type", feature.type)
            property("Location · 1-based inclusive", feature.rawLocation)
            property("Orientation", Set(feature.location.segments.map { $0.strand.rawValue }).sorted().joined(separator: " / "))
            if feature.location.hasUnresolvedParts { Text("Location retained; some positions cannot be drawn.").font(.caption).foregroundStyle(.orange) }
            if let selection = model.sequenceSelection { AnalysisSection(model: model, record: record, selection: selection).padding(.vertical, 4) }
            if let translation = Translation.evaluate(feature, bases: record.bases) {
                Text(translation.message).font(.caption).foregroundStyle(translation.disagrees ? Color.orange : Color.secondary)
                if let derived = translation.derived { property("DNA-derived translation · shown above bases", derived) }
                if let source = translation.source { property("Stored /translation", source) }
            }
            ForEach(Array(feature.qualifiers.enumerated()), id: \.offset) { _, qualifier in
                property("/" + qualifier.key, qualifier.value ?? "Present")
            }
            property("Provenance", feature.provenance)
        }
    }

    private func property(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(size: 12)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var status: some View {
        HStack(spacing: 12) {
            if model.busy { ProgressView().controlSize(.mini) }
            if model.comparisonVisible {
                Text("Read-only comparison · reference coordinates preserved")
            } else if let fragment = model.selectedFragment {
                Text("Fragment \(fragment.id + 1) · \(fragment.length.formatted()) bp\(fragment.wrapsOrigin ? " · crosses origin" : "")")
            } else if let selection = model.sequenceSelection {
                Text(selection.ranges.map { "\($0.lowerBound + 1)–\($0.upperBound)" }.joined(separator: ", ") + " · \(selection.count.formatted()) bp")
                    .lineLimit(1).help(selection.copyUnavailable ?? "⌘C forward DNA · ⇧⌘C reverse complement")
                if let reason = selection.copyUnavailable { Text(reason).lineLimit(1).help(reason) }
                else {
                    if let gc = model.selectionGC { Text(String(format: "GC %.1f%%", gc)) }
                    Text("⌘C forward · ⇧⌘C reverse complement")
                }
            } else {
                Text(model.message).lineLimit(1).help(model.message)
            }
            Spacer(minLength: 16)
            HoverReadout(hover: model.hover, fallback: "\(model.active?.summary.length.formatted() ?? "—") bp")
        }.font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
    }
}

struct QuickLookItem: Identifiable { let id: String }
