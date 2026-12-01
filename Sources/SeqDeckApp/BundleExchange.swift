import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SeqDeckCore

// Export as SeqDeck Bundle… writes the chosen records
// (current versions or full history, always with their original import files) to one file
// outside the library. Import SeqDeck Bundle…, a Finder open or a drop previews a validated
// private copy, then imports the checked records as NEW records in one transaction: a bundle
// never merges into or replaces a record. Library Undo moves the imported records to Trash.

enum BundleFile {
    static let fileExtension = "seqdeck"
    /// Declared (exported, Owner rank) in the app's Info.plist by scripts/build-app.sh.
    static let typeIdentifier = "com.chasekayrouz.seqdeck.bundle"
    /// The declared type in the built app; a dynamic type with the same extension elsewhere (tests).
    static var contentType: UTType { UTType(filenameExtension: fileExtension, conformingTo: .data) ?? .data }
    static func isBundle(_ url: URL) -> Bool { url.pathExtension.lowercased() == fileExtension }
}

extension LibraryChange {
    static let bundleImportTitle = "Import Bundle"
}

// MARK: Routing and shared helpers

extension AppModel {
    /// Any bundle, export or record-restore sheet; Finder opens wait while one is shown.
    var bundleExchangePresented: Bool { bundleImport != nil || bundleExport != nil || backupRecordRestore != nil }

    /// `.seqdeck` files take the bundle preview, one at a time, never the sequence import review.
    /// Returns the sequence files to review now, or nil when a bundle preview started instead.
    /// Bundles not shown yet wait, in order, ahead of later opens.
    func routeBundles(_ urls: [URL], destination: String?, scratch: Bool) -> [URL]? {
        let bundles = urls.filter(BundleFile.isBundle)
        guard !bundles.isEmpty else { return urls }
        let files = urls.filter { !BundleFile.isBundle($0) }
        let waiting = files.isEmpty ? Array(bundles.dropFirst()) : bundles
        pendingImports.insert(contentsOf: waiting.map { PendingImport(urls: [$0], destination: destination, scratch: scratch) }, at: 0)
        if !files.isEmpty { return files }
        reviewBundle(at: bundles[0], destination: destination, scratch: scratch)
        return nil
    }

    /// No bundle session outlives a replaced library.
    func resetBundleExchange() {
        bundleImport?.task?.cancel(); bundleImport = nil
        bundleExport?.task?.cancel(); bundleExport = nil
        backupRecordRestore?.task?.cancel(); backupRecordRestore = nil
    }

    /// Selects records just created in the library, showing their destination when the current
    /// listing leaves them out, and opens the first few as tabs (the first one active).
    func revealCreatedRecords(_ ids: [String], scratch: Bool, folderID: String?) async {
        library.didCommit(from: self, ids: Set(ids))
        await refresh()
        if Set(records.map(\.id)).isDisjoint(with: ids) {
            let destination = scratch ? Self.scratchpadLocation : folderID ?? "root"
            if location != destination || globalSearch { globalSearch = false; location = destination; await refresh() }
        }
        selection = Set(ids).intersection(Set(records.map(\.id)))
        for id in ids.prefix(Self.revealedTabLimit) { await open(id, duringOperation: true) }
        if let first = ids.first, tabs.contains(where: { $0.id == first }) { activeID = first }
    }
    static let revealedTabLimit = 5

    /// "4 records", "1 record".
    nonisolated static func recordCount(_ count: Int) -> String { "\(count.formatted()) record\(count == 1 ? "" : "s")" }
    nonisolated static func folderCount(_ count: Int) -> String { "\(count.formatted()) folder\(count == 1 ? "" : "s")" }
}

// MARK: Import

/// One bundle being previewed or imported. The preview is read off the main actor; rows hold
/// display strings computed once.
@MainActor final class BundleImportSession: ObservableObject, Identifiable {
    enum Phase: Equatable { case reading, ready, importing, failed(String) }

    struct Row: Identifiable {
        let id: String
        let name: String
        let circular: Bool
        let length: String
        let topology: String
        let features: String
        let versions: String
        let hasNotes: Bool
        let isScratch: Bool
        /// Where it lived in the exporting library and its original file.
        let origin: String
        let badges: [DuplicateBadge]
        let duplicateCount: Int
        /// The record is already here, or was copied here before.
        let related: String?
        /// Pastes from records outside the bundle, in plain words.
        let foreignPastes: String?
    }

    let id = UUID()
    let url: URL
    @Published var phase = Phase.reading
    @Published private(set) var preview: BundlePreview?
    @Published private(set) var rows: [Row] = []
    @Published var included = Set<String>()
    /// The destination folder (nil: the repository root); unused with `scratch`.
    @Published var folderID: String?
    @Published var scratch: Bool
    @Published var recreateFolderPaths = false
    @Published var failure: String?
    private(set) var exactDuplicates = Set<String>()
    var task: Task<Void, Never>?

    init(url: URL, folderID: String?, scratch: Bool) {
        self.url = url; self.folderID = folderID; self.scratch = scratch
    }

    /// Every record starts included, duplicates too; Skip Duplicates unchecks exact ones.
    func load(_ preview: BundlePreview, related: [String: RecordSummary], place: (RecordSummary) -> String) {
        self.preview = preview
        if preview.records.isEmpty { scratch = false }
        rows = Self.rows(preview, related: related, place: place)
        included = Set(preview.records.map(\.id))
        exactDuplicates = Set(preview.records.filter(\.isExactDuplicate).map(\.id))
        phase = .ready
    }

    /// Bundle record IDs left out of the import.
    var skipping: Set<String> { Set(preview?.records.map(\.id) ?? []).subtracting(included) }

    var recreatesFolders: Bool { recreateFolderPaths && !scratch && (preview?.folderCount ?? 0) > 0 }
    var folderOnly: Bool { preview?.records.isEmpty == true }
    var hasSelection: Bool { !included.isEmpty || (folderOnly && recreatesFolders) }

    /// "From another SeqDeck library · Full history (12 versions) · Exported 17 Nov 2026 at 15:04"
    var facts: String? {
        guard let preview else { return nil }
        let history = preview.history == .head ? "Current versions only"
            : "Full history (\(preview.versionCount.formatted()) version\(preview.versionCount == 1 ? "" : "s"))"
        return [preview.isFromThisLibrary ? "Exported from this library" : "From another SeqDeck library", history,
                "Exported \(DisplayDate.short(preview.createdAt))"].joined(separator: " · ")
    }

    static func rows(_ preview: BundlePreview, related: [String: RecordSummary], place: (RecordSummary) -> String) -> [Row] {
        preview.records.map { record in
            let path = record.folderDisplayPath
            let folder = record.isScratch ? "the Scratchpad" : path.isEmpty ? "the repository root" : path
            let versions = record.versionCount
            return Row(id: record.id, name: record.name, circular: record.topology == .circular, length: "\(record.length.formatted()) bp",
                       topology: record.topology == .unknown ? "Unknown" : record.topology.rawValue.capitalized,
                       features: record.featureCount.formatted(), versions: versions.formatted(),
                       hasNotes: record.notes != nil, isScratch: record.isScratch,
                       origin: "From \(folder) · original file \(record.sourceFilename)",
                       badges: DuplicateBadge.badges(record.duplicates, place: place), duplicateCount: record.duplicates.count,
                       related: relatedText(record, preview: preview, related: related, place: place),
                       foreignPastes: record.externalPasteSources == 0 ? nil
                           : "\(record.externalPasteSources == 1 ? "One pasted region came" : "\(record.externalPasteSources) pasted regions came") from records that are not in this bundle. SeqDeck checked the DNA by replaying the history, but cannot compare those regions with their sources.")
        }
    }

    /// The library records this bundle record already is (an export from this library) or that
    /// were copied from it before. Importing never merges with them.
    static func relatedText(_ record: BundlePreview.Record, preview: BundlePreview, related: [String: RecordSummary],
                            place: (RecordSummary) -> String) -> String? {
        guard !record.relatedRecordIDs.isEmpty else { return nil }
        let known = record.relatedRecordIDs.compactMap { related[$0] }
        func named(_ summary: RecordSummary) -> String {
            "“\(summary.name)” (\(summary.deletedAt == nil ? place(summary) : "in Trash"))"
        }
        let original = preview.isFromThisLibrary ? related[record.id] : nil
        let copies = known.filter { $0.id != original?.id }
        var parts = [String]()
        if let original { parts.append("This is \(named(original)) in this library") }
        if let first = copies.first {
            let more = copies.count > 1 ? " and \(copies.count - 1) more" : ""
            parts.append("\(original == nil ? "Copied" : "copied") here before as \(named(first))\(more)")
        }
        if parts.isEmpty { parts.append("Already in this library") }
        return parts.joined(separator: "; ") + ". Importing adds another independent copy."
    }
}

extension AppModel {
    /// File ▸ Import SeqDeck Bundle….
    func promptImportBundle() {
        guard canReviewImport else { NSSound.beep(); return }
        let panel = NSOpenPanel()
        panel.title = "Import SeqDeck Bundle"
        panel.message = "Records in a bundle are imported as new, independent records. You can review them before anything is stored."
        panel.prompt = "Preview"
        panel.allowedContentTypes = [BundleFile.contentType]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        reviewBundle(at: url, destination: inScratchpad ? nil : importDestination, scratch: inScratchpad)
    }

    /// Shows the bundle preview at once and validates a private copy off the main actor.
    func reviewBundle(at url: URL, destination: String?, scratch: Bool) {
        guard let repository else { return }
        guard bundleImport == nil else { pendingImports.insert(PendingImport(urls: [url], destination: destination, scratch: scratch), at: 0); return }
        let session = BundleImportSession(url: url, folderID: destination, scratch: scratch)
        bundleImport = session
        session.task = Task { [weak self, weak session] in
            do {
                let preview = try await repository.previewBundle(at: url)
                let ids = Set(preview.records.flatMap(\.relatedRecordIDs))
                var related = [String: RecordSummary]()
                if !ids.isEmpty {
                    for trash in [false, true] {
                        for summary in try await repository.records(matching: LibraryQuery(trash: trash, ids: ids, scratchpad: .included)) { related[summary.id] = summary }
                    }
                }
                guard !Task.isCancelled, let self, let session, self.bundleImport === session else { return }
                session.load(preview, related: related) { self.placementPath($0) }
            } catch {
                guard !Task.isCancelled, let self, let session, self.bundleImport === session else { return }
                session.phase = .failed(error.localizedDescription)
            }
        }
    }

    /// Imports the checked records atomically as new records, then selects and opens them.
    func commitBundleImport(_ session: BundleImportSession) async {
        guard bundleImport === session, let preview = session.preview, let repository, canMutate, session.phase == .ready, session.hasSelection else { return }
        session.phase = .importing
        session.failure = nil
        busy = true
        defer { busy = false }
        let folder = session.scratch ? nil : session.folderID
        let ids: [String]
        let recreate = session.recreatesFolders
        do {
            ids = try await repository.importBundle(preview, folderID: folder, skipping: session.skipping, scratch: session.scratch,
                                                   recreateFolderPaths: recreate)
        } catch {
            session.failure = "Nothing was imported. " + error.localizedDescription
            session.phase = .ready
            return
        }
        // The records exist even if reading their placements fails; Undo is then unavailable.
        let placements = ids.isEmpty ? nil : try? await repository.recordPlacements(ids: ids)
        if let placements {
            libraryUndo.record(LibraryChange.creation(LibraryChange.bundleImportTitle, placements: placements))
        }
        session.task = nil
        bundleImport = nil
        let place = session.scratch ? "the Scratchpad" : folderDisplayPath(folder)
        if ids.isEmpty {
            message = "Recreated \(Self.folderCount(preview.folderCount)) from “\(session.url.lastPathComponent)” under \(place)"
            library.didCommit(from: self, ids: [])
            await refresh()
        } else {
            let created = recreate ? "under \(place) using the bundled folder paths" : "into \(place) as new records"
            message = "Imported \(Self.recordCount(ids.count)) from “\(session.url.lastPathComponent)” \(created) · Undo moves \(ids.count == 1 ? "it" : "them") to Trash"
            let firstFolder = placements?.first(where: { $0.id == ids.first })?.folderID
            await revealCreatedRecords(ids, scratch: session.scratch, folderID: firstFolder ?? folder)
        }
    }

    /// Cancel: stops reading and reviews any files that arrived meanwhile.
    func endBundleImport(_ session: BundleImportSession) {
        session.task?.cancel(); session.task = nil
        if bundleImport === session { bundleImport = nil }
        flushPendingOpens()
    }
}

// MARK: Export

@MainActor final class BundleExportSession: ObservableObject, Identifiable {
    enum Phase { case reading, options, writing, finished(BundleExportResult, bytes: Int), failed(String) }
    let id = UUID()
    /// Live records, in library display order.
    private(set) var recordIDs: [String]
    private(set) var names: [String]
    let folderName: String?
    private(set) var subtree: BundleSubtree?
    @Published var history = BundleHistory.head
    @Published var estimate: BundleSizeEstimate?
    @Published var phase = Phase.options
    var task: Task<Void, Never>?

    init(recordIDs: [String], names: [String], folderName: String? = nil) {
        self.recordIDs = recordIDs; self.names = names; self.folderName = folderName
        if folderName != nil { phase = .reading }
    }

    func load(_ subtree: BundleSubtree) {
        self.subtree = subtree
        recordIDs = subtree.records.map(\.id)
        names = subtree.records.map(\.name)
        phase = .options
    }

    var canSave: Bool {
        switch phase {
        case .options, .failed: return folderName == nil || subtree != nil
        default: return false
        }
    }

    var writing: Bool { if case .writing = phase { return true }; return false }

    var suggestedFilename: String {
        LibraryExportNames.safe(subtree?.root.name ?? (names.count == 1 ? names[0] : "SeqDeck \(names.count) records")) + "." + BundleFile.fileExtension
    }

    /// "pUC19", "pUC19 and pET-28a", "pUC19, pET-28a and 3 more".
    var title: String {
        switch names.count {
        case 0: return ""
        case 1: return "“\(names[0])”"
        case 2: return "“\(names[0])” and “\(names[1])”"
        default: return "“\(names[0])”, “\(names[1])” and \(names.count - 2) more"
        }
    }

    func sizeText(_ history: BundleHistory) -> String? {
        guard let estimate else { return nil }
        let size = "about " + ByteCountFormatter.string(fromByteCount: Int64(estimate.bytes(history)), countStyle: .file)
        guard history == .full else { return size }
        let versions = estimate.versions(.full)
        return size + ", \(versions.formatted()) version\(versions == 1 ? "" : "s")"
    }
}

extension AppModel {
    /// What Export as SeqDeck Bundle… shares: `ids` (a context menu's rows) or the library
    /// selection, in display order, else the active record. Trash records and scratch tabs are left out.
    func bundleExportTargets(_ ids: Set<String>? = nil) -> [RecordSummary] {
        let chosen = ids ?? selection
        if !chosen.isEmpty { return records.filter { chosen.contains($0.id) && $0.deletedAt == nil } }
        guard ids == nil, let active, !isScratchTab(active.id), active.summary.deletedAt == nil else { return [] }
        return [active.summary]
    }

    func canExportBundle(_ ids: Set<String>? = nil) -> Bool {
        repository != nil && exportBlocker == nil && !bundleExchangePresented && !bundleExportTargets(ids).isEmpty
    }

    func promptBundleExport(_ ids: Set<String>? = nil) {
        let targets = bundleExportTargets(ids)
        guard canExportBundle(ids), !importPresentationBlocked, importReviewPending == nil else { return }
        let session = BundleExportSession(recordIDs: targets.map(\.id), names: targets.map(\.name))
        bundleExport = session
        guard let repository else { return }
        session.task = Task { [weak session] in
            let estimate = try? await repository.estimateBundleSize(recordIDs: targets.map(\.id))
            guard !Task.isCancelled, let session else { return }
            session.estimate = estimate
        }
    }

    func canExportBundleFolder(_ folderID: String) -> Bool {
        repository != nil && exportBlocker == nil && !bundleExchangePresented && folders.contains { $0.id == folderID }
    }

    func promptBundleFolderExport(_ folder: Folder) {
        guard canExportBundleFolder(folder.id), let repository, !importPresentationBlocked, importReviewPending == nil else { return }
        let session = BundleExportSession(recordIDs: [], names: [], folderName: folderLabel(folder))
        bundleExport = session
        session.task = Task { [weak session] in
            do {
                let subtree = try await repository.previewBundleSubtree(folderID: folder.id)
                guard !Task.isCancelled, let session else { return }
                session.load(subtree)
                if !subtree.records.isEmpty {
                    let estimate = try? await repository.estimateBundleSize(recordIDs: subtree.records.map(\.id))
                    if !Task.isCancelled { session.estimate = estimate }
                }
            } catch {
                if !Task.isCancelled { session?.phase = .failed(error.localizedDescription) }
            }
        }
    }

    /// Asks where to save; locations inside the library folder are refused in the panel itself.
    func chooseBundleDestination(_ session: BundleExportSession) {
        guard bundleExport === session, session.canSave, bundleExportAllowed(session) else { return }
        let panel = NSSavePanel()
        panel.title = "Export as SeqDeck Bundle"
        panel.prompt = "Export"
        panel.message = "Choose a location outside the SeqDeck library. Existing files are never replaced."
        panel.allowedContentTypes = [BundleFile.contentType]
        panel.nameFieldStringValue = session.suggestedFilename
        panel.isExtensionHidden = false
        panel.canCreateDirectories = true
        let guardian = ProtectedLocationPanelDelegate(protected: [libraryDirectory, backupDirectory])
        panel.delegate = guardian
        Task {
            guard bundleExport === session, bundleExportAllowed(session) else { return }
            let response: NSApplication.ModalResponse
            if let window = nativeWindow ?? NSApp.keyWindow, window.attachedSheet == nil { response = await panel.beginSheetModal(for: window) } else { response = panel.runModal() }
            withExtendedLifetime(guardian) {}
            guard response == .OK, let url = panel.url else { return }
            await exportBundle(session, to: url)
        }
    }

    /// Writes, validates and publishes the bundle on the repository actor; the library is only read.
    func exportBundle(_ session: BundleExportSession, to url: URL) async {
        guard bundleExport === session, let repository, session.canSave, bundleExportAllowed(session) else { return }
        session.phase = .writing
        busy = true
        defer { busy = false }
        do {
            let result: BundleExportResult
            if let subtree = session.subtree {
                result = try await repository.exportBundle(subtree: subtree, history: session.history, to: url, protecting: libraryDirectory)
            } else {
                result = try await repository.exportBundle(recordIDs: session.recordIDs, history: session.history, to: url, protecting: libraryDirectory)
            }
            let bytes = (try? FileManager.default.attributesOfItem(atPath: result.url.path)[.size] as? Int) ?? 0
            session.phase = .finished(result, bytes: bytes)
            let count = session.subtree == nil ? Self.recordCount(result.recordCount)
                : "\(Self.folderCount(result.folderCount)) and \(Self.recordCount(result.recordCount))"
            message = "Exported \(count) to “\(result.url.lastPathComponent)”"
        } catch {
            session.phase = .failed(error.localizedDescription)
        }
    }

    /// Like `exportAllowed`, but the open bundle sheet shows why under "The bundle was not saved."
    private func bundleExportAllowed(_ session: BundleExportSession) -> Bool {
        guard let blocker = exportBlocker else { return true }
        session.phase = .failed("Export as SeqDeck Bundle is unavailable: \(blocker)")
        return false
    }

    func endBundleExport(_ session: BundleExportSession) {
        guard !session.writing else { return }
        session.task?.cancel(); session.task = nil
        if bundleExport === session { bundleExport = nil }
        flushPendingOpens()
    }
}

/// Refuses save locations inside protected folders while the panel is still open.
final class ProtectedLocationPanelDelegate: NSObject, NSOpenSavePanelDelegate {
    let protected: [URL]
    init(protected: [URL]) { self.protected = protected }
    func panel(_ sender: Any, validate url: URL) throws {
        for directory in protected { try SafeExport.validate(url, protectedDirectory: directory) }
        if FileManager.default.fileExists(atPath: url.path) {
            throw SeqDeckError.message("“\(url.lastPathComponent)” already exists. SeqDeck never replaces files; choose a new name.")
        }
    }
}

// MARK: Views

/// A duplicate match shown under a record name, as in the import review.
struct DuplicateBadge: Hashable {
    let text: String
    let kind: String
    let exact: Bool

    /// The first eight matches; counts and Skip Duplicates use them all.
    static func badges(_ duplicates: [ImportDuplicate], place: (RecordSummary) -> String) -> [DuplicateBadge] {
        duplicates.prefix(8).map { duplicate in
            let location = place(duplicate.record)
            let exact = duplicate.match == .sameDNAAndTopology
            return DuplicateBadge(text: duplicate.inTrash ? "Already in Trash: \(duplicate.record.name) (from \(location))" : "Already in library: \(duplicate.record.name) (\(location))",
                                  kind: exact ? "same DNA and topology" : "same DNA, different topology", exact: exact)
        }
    }
}

/// Exact matches are orange; same DNA with another topology is neutral.
struct DuplicateBadgeLine: View {
    let badges: [DuplicateBadge]
    let count: Int
    var body: some View {
        if let first = badges.first {
            let rest = count - 1
            let badge = Label(first.text, systemImage: first.exact ? "doc.on.doc.fill" : "doc.on.doc")
                .lineLimit(1).truncationMode(.middle)
                .padding(.horizontal, 7).padding(.vertical, 1)
                .foregroundStyle(first.exact ? Color.orange : Color.secondary)
                .background((first.exact ? Color.orange : Color.secondary).opacity(0.13), in: Capsule())
            let more = Text("+\(rest) more").foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { badge; Text(first.kind).foregroundStyle(.secondary).lineLimit(1); if rest > 0 { more } }
                HStack(spacing: 6) { badge; if rest > 0 { more } }
            }
            .font(.caption)
            .help(badges.map { "\($0.text) · \($0.kind)" }.joined(separator: "\n") + (count > badges.count ? "\nShowing \(badges.count) of \(count.formatted()) matches." : ""))
        }
    }
}

/// The repository root and every folder, by path.
struct FolderDestinationPicker: View {
    @ObservedObject var model: AppModel
    @Binding var folderID: String?
    var body: some View {
        Picker("Destination", selection: $folderID) {
            Label("Repository Root", systemImage: "tray").tag(String?.none)
            ForEach(folders, id: \.id) { folder in Label(folder.path, systemImage: "folder").tag(Optional(folder.id)) }
        }
    }
    private var folders: [(id: String, path: String)] {
        model.folders.map { ($0.id, model.folderDisplayPath($0.id)) }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }
}

/// Bundle, export and record-restore sheets; attached once to the main window. Every
/// dismissal goes through the sheet's own Cancel or Done, which ends its session.
struct BundleExchangeSheets: ViewModifier {
    @ObservedObject var model: AppModel
    func body(content: Content) -> some View {
        content
            .sheet(item: $model.bundleImport, onDismiss: { model.flushPendingOpens() }) { session in BundleImportSheet(model: model, session: session) }
            .sheet(item: $model.bundleExport, onDismiss: { model.flushPendingOpens() }) { session in BundleExportSheet(model: model, session: session) }
            .sheet(item: $model.backupRecordRestore, onDismiss: { model.flushPendingOpens() }) { session in BackupRecordRestoreSheet(model: model, session: session) }
    }
}

struct BundleImportSheet: View {
    @ObservedObject var model: AppModel
    @ObservedObject var session: BundleImportSession
    private let lengthWidth = 96.0, topologyWidth = 76.0, featuresWidth = 64.0, versionsWidth = 64.0

    var body: some View {
        VStack(spacing: 0) {
            header.padding(.horizontal, 18).padding(.vertical, 14)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer.padding(.horizontal, 18).padding(.vertical, 12)
        }
        .frame(minWidth: 740, idealWidth: 860, maxWidth: .infinity, minHeight: 440, idealHeight: 580, maxHeight: .infinity)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "shippingbox").font(.system(size: 26)).foregroundStyle(.teal)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Import SeqDeck Bundle").font(.headline)
                    Text(session.url.lastPathComponent).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(session.url.path)
                }
                if let facts = session.facts { Text(facts).font(.callout).foregroundStyle(.secondary) }
                if let preview = session.preview, preview.folderCount > 0 {
                    let root = preview.subtreeName.map { " · \($0)" } ?? ""
                    Text(AppModel.folderCount(preview.folderCount) + root).font(.callout).foregroundStyle(.secondary)
                }
                Text("Every record becomes a new, independent record with its own history. Nothing is merged into records already in this library, even records the bundle came from.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                if let warnings = session.preview?.warnings, !warnings.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(warnings, id: \.self) { warning in
                            Label(warning, systemImage: "info.circle").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }.font(.caption).padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder private var content: some View {
        switch session.phase {
        case .reading:
            VStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Checking the bundle…").foregroundStyle(.secondary)
                Text("SeqDeck validates a private copy, including every version and original file. Nothing is stored until you choose Import.")
                    .font(.caption).foregroundStyle(.tertiary).multilineTextAlignment(.center).frame(maxWidth: 440)
            }
        case .failed(let message):
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle").font(.title).foregroundStyle(.orange)
                Text("SeqDeck could not open this bundle.").font(.headline)
                Text(message).foregroundStyle(.secondary).multilineTextAlignment(.center).textSelection(.enabled).frame(maxWidth: 480)
                Text("Nothing was imported, and the file was not changed.").font(.caption).foregroundStyle(.tertiary)
            }.padding()
        case .ready where session.folderOnly, .importing where session.folderOnly:
            Text("This bundle contains folders only. Enable Recreate folder paths to add them to the library.")
                .foregroundStyle(.secondary).padding()
        case .ready, .importing:
            VStack(spacing: 0) {
                columnHeader.padding(.horizontal, 18).padding(.vertical, 6)
                Divider()
                List(session.rows) { row in rowView(row) }
                    .listStyle(.inset)
                    .disabled(session.phase == .importing)
            }
        }
    }

    private var columnHeader: some View {
        HStack(spacing: 10) {
            Toggle("Include all", isOn: Binding(get: { !session.included.isEmpty && session.included.count == session.rows.count },
                                                set: { all in session.included = all ? Set(session.rows.map(\.id)) : [] }))
                .toggleStyle(.checkbox).labelsHidden().help("Include or exclude every record")
                .disabled(session.rows.isEmpty || session.phase == .importing)
            Text("Record").frame(maxWidth: .infinity, alignment: .leading)
            Text("Length").frame(width: lengthWidth, alignment: .trailing)
            Text("Topology").frame(width: topologyWidth, alignment: .leading)
            Text("Features").frame(width: featuresWidth, alignment: .trailing)
            Text("Versions").frame(width: versionsWidth, alignment: .trailing)
        }.font(.caption.weight(.medium)).foregroundStyle(.secondary)
    }

    private func rowView(_ row: BundleImportSession.Row) -> some View {
        let on = session.included.contains(row.id)
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Toggle("Include \(row.name)", isOn: Binding(get: { session.included.contains(row.id) }, set: { include(row.id, $0) }))
                .toggleStyle(.checkbox).labelsHidden()
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: row.circular ? "circle.dashed" : "line.3.horizontal").foregroundStyle(.teal)
                    Text(row.name).lineLimit(1).truncationMode(.middle).foregroundStyle(on ? .primary : .secondary).help(row.name)
                    if row.hasNotes { Image(systemName: "note.text").foregroundStyle(.secondary).help("Has notes; they are imported with the record") }
                }
                Text(row.origin).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(row.origin)
                if !row.badges.isEmpty { DuplicateBadgeLine(badges: row.badges, count: row.duplicateCount) }
                if let related = row.related {
                    Label(related, systemImage: "link").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if let foreign = row.foreignPastes {
                    Label(foreign, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(row.length).monospacedDigit().frame(width: lengthWidth, alignment: .trailing).foregroundStyle(.secondary)
            Text(row.topology).frame(width: topologyWidth, alignment: .leading).foregroundStyle(.secondary)
            Text(row.features).monospacedDigit().frame(width: featuresWidth, alignment: .trailing).foregroundStyle(.secondary)
            Text(row.versions).monospacedDigit().frame(width: versionsWidth, alignment: .trailing).foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .contextMenu {
            Button(on ? "Exclude" : "Include") { include(row.id, !on) }
            Button("Include Only This Record") { session.included = [row.id] }
            Divider()
            Button("Copy Name") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(row.name, forType: .string) }
        }
    }

    private var footer: some View {
        let count = session.included.count, ready = session.phase == .ready
        let skippable = session.exactDuplicates.intersection(session.included).count
        return VStack(alignment: .leading, spacing: 10) {
            if let failure = session.failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                Text("Destination").foregroundStyle(session.scratch ? .secondary : .primary)
                FolderDestinationPicker(model: model, folderID: $session.folderID).labelsHidden().frame(maxWidth: 300, alignment: .leading)
                    .disabled(session.scratch || session.phase == .importing)
                Toggle("Import into Scratchpad", isOn: $session.scratch)
                    .toggleStyle(.checkbox).disabled(session.phase == .importing || session.folderOnly)
                    .help("Scratchpad records are real, versioned records outside every folder. All Sequences and search leave them out.")
                Spacer()
            }
            if (session.preview?.folderCount ?? 0) > 0 {
                Toggle("Recreate folder paths", isOn: $session.recreateFolderPaths)
                    .toggleStyle(.checkbox).disabled(session.scratch || session.phase == .importing)
                if session.recreatesFolders {
                    Text(folderImportDetail)
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 10) {
                if !session.exactDuplicates.isEmpty {
                    Button("Skip Duplicates\(skippable > 0 ? " (\(skippable))" : "")") { session.included.subtract(session.exactDuplicates) }
                        .disabled(skippable == 0 || !ready)
                        .help("Unchecks records whose DNA and topology exactly match a library record or a record in Trash.")
                }
                if session.phase == .importing { ProgressView().controlSize(.small); Text("Importing…").foregroundStyle(.secondary) }
                Spacer()
                if !session.folderOnly && (ready || session.phase == .importing) {
                    Text("\(count.formatted()) of \(session.rows.count.formatted()) selected").foregroundStyle(.secondary).monospacedDigit()
                }
                Button("Cancel") { model.endBundleImport(session) }
                    .keyboardShortcut(.cancelAction).disabled(session.phase == .importing)
                Button(session.folderOnly ? "Import Folders" : count == 0 ? "Import" : "Import \(count.formatted()) Record\(count == 1 ? "" : "s")") {
                    Task { await model.commitBundleImport(session) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!ready || !session.hasSelection || !model.canMutate)
            }
        }
    }

    private var folderImportDetail: String {
        if session.folderOnly { return "Adds new folders under the destination." }
        let scope = session.skipping.isEmpty ? "All bundled folders will be created under the destination."
            : "Only the checked records’ folder paths will be created under the destination."
        return scope + " Undo moves the imported records to Trash and leaves the folders in place."
    }

    private func include(_ id: String, _ on: Bool) {
        if on { session.included.insert(id) } else { session.included.remove(id) }
    }
}

struct BundleExportSheet: View {
    @ObservedObject var model: AppModel
    @ObservedObject var session: BundleExportSession

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "shippingbox").font(.system(size: 26)).foregroundStyle(.teal)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Export as SeqDeck Bundle").font(.headline)
                    if let folder = session.folderName {
                        Text("Folder “\(folder)”").foregroundStyle(.secondary).lineLimit(2)
                        if let subtree = session.subtree {
                            Text("\(AppModel.folderCount(subtree.folders.count)) · \(AppModel.recordCount(subtree.records.count))")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    } else {
                        Text("\(AppModel.recordCount(session.recordIDs.count)): \(session.title)")
                            .foregroundStyle(.secondary).lineLimit(2).truncationMode(.tail)
                    }
                }
            }
            content
            footer
        }
        .padding(20).frame(width: 540)
    }

    @ViewBuilder private var content: some View {
        switch session.phase {
        case .reading:
            HStack { ProgressView().controlSize(.small); Text("Reading the folder…") }
        case .options:
            VStack(alignment: .leading, spacing: 12) {
                if session.subtree != nil {
                    Text("Includes all nested folders, empty folders and live records. Trash is excluded.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if !session.recordIDs.isEmpty {
                    if session.subtree != nil { Text(session.title).font(.callout).lineLimit(2) }
                    Picker("Include", selection: $session.history) {
                        Text("Current versions only (smaller)").tag(BundleHistory.head)
                        Text("Full history").tag(BundleHistory.full)
                    }
                    .pickerStyle(.radioGroup)
                    Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .frame(minHeight: 36, alignment: .topLeading)
                    Label {
                        Text("The bundle includes the original import files. The recipient gets independent copies of the records.")
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: { Image(systemName: "info.circle") }
                    .font(.callout).foregroundStyle(.secondary)
                }
            }
        case .writing:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Writing the bundle…")
                    Text("SeqDeck checks it exactly as an importer would before saving it. The library is only read.").font(.caption).foregroundStyle(.secondary)
                }
            }
        case .finished(let result, let bytes):
            VStack(alignment: .leading, spacing: 6) {
                Label("Bundle saved", systemImage: "checkmark.circle.fill").font(.title3.weight(.semibold)).foregroundStyle(.green)
                Text(result.url.lastPathComponent).textSelection(.enabled).lineLimit(1).truncationMode(.middle).help(result.url.path)
                let folders = session.subtree == nil ? "" : "\(AppModel.folderCount(result.folderCount)) · "
                Text("\(folders)\(AppModel.recordCount(result.recordCount)) · \(result.versionCount.formatted()) version\(result.versionCount == 1 ? "" : "s") · \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))")
                    .foregroundStyle(.secondary)
            }
        case .failed(let message):
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text("The bundle was not saved.").fontWeight(.medium)
                    Text(message).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red) }
        }
    }

    private var detail: String {
        let size = session.sizeText(session.history).map { " Estimated size: \($0)." } ?? (session.estimate == nil ? " Estimating size…" : "")
        switch session.history {
        case .head: return "Each record’s current DNA, features, metadata and notes." + size
        case .full: return "Every version from the first, with what each change did, so the recipient can browse and compare the history." + size
        }
    }

    @ViewBuilder private var footer: some View {
        HStack {
            switch session.phase {
            case .finished(let result, _):
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([result.url]) }
                Spacer()
                Button("Done") { model.endBundleExport(session) }.keyboardShortcut(.defaultAction)
                // Esc closes too; a Return-bound Done alone would leave Esc doing nothing.
                Button("") { model.endBundleExport(session) }.keyboardShortcut(.cancelAction).frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
            default:
                Spacer()
                if session.writing { ProgressView().controlSize(.small) }
                Button("Cancel") { model.endBundleExport(session) }.keyboardShortcut(.cancelAction).disabled(session.writing)
                Button(isFailed ? "Choose Another Location…" : "Export…") { model.chooseBundleDestination(session) }
                    .keyboardShortcut(.defaultAction).disabled(!session.canSave || model.exportBlocker != nil)
            }
        }
    }

    private var isFailed: Bool { if case .failed = session.phase { return true }; return false }
}

// MARK: Menus

/// File ▸ Import SeqDeck Bundle….
struct BundleImportMenuItem: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Button("Import SeqDeck Bundle…") { model.promptImportBundle() }
            .disabled(!model.canReviewImport || model.inTrash)
    }
}

/// Repository ▸ Export as SeqDeck Bundle… (selection, else the active record).
struct BundleExportMenuItem: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Button("Export as SeqDeck Bundle…") { model.promptBundleExport() }.disabled(!model.canExportBundle())
    }
}

// MARK: Record History

extension RecordHistoryState {
    /// "Restored from backup “file”, version N" for a record restored from a backup, read from
    /// its `backup_restore` link and the name remembered when it was restored.
    func loadExchangeOrigin(model: AppModel) async {
        guard let repository, let link = try? await repository.recordLinks(recordID: recordID).last(where: { $0.kind == .backupRestore }) else { return }
        restoreOrigin = model.backupRestoreOrigin(recordID: recordID).map { "Restored from backup “\($0.file)”, version \($0.version)" }
            ?? "Restored from a backup on \(DisplayDate.short(link.createdAt))"
    }
}
