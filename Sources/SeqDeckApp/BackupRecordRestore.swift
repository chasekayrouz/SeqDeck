import AppKit
import SwiftUI
import SeqDeckCore

// Restore Records from Backup… lists a backup's records, read from
// a validated private copy, and copies the checked ones into this library as NEW records with
// their full history and a `backup_restore` link. The current library is never replaced, and
// nothing in it is changed or deleted. Library Undo moves the restored records to Trash.

extension LibraryChange {
    static let backupRecordsRestoreTitle = "Restore Records from Backup"
}

@MainActor final class BackupRecordRestoreSession: ObservableObject, Identifiable {
    enum Phase: Equatable { case reading, ready, restoring, failed(String) }

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All", missing = "Missing", changed = "Changed", identical = "Identical", trash = "In Trash"
        var id: String { rawValue }
        func includes(_ row: Row) -> Bool {
            switch self {
            case .all: return true
            case .missing: return row.status == .missing
            case .changed: return row.status == .localIsNewer || row.status == .diverged
            case .identical: return row.status == .identical
            case .trash: return row.inTrash
            }
        }
    }

    struct Row: Identifiable {
        let id: String
        let name: String
        let circular: Bool
        let length: String
        let topology: String
        let features: String
        let versions: String
        let status: BackupRecordStatus
        /// Where it was in the backup: a folder path or the Scratchpad, and Trash.
        let place: String
        let inTrash: Bool
        let hasNotes: Bool
        let badges: [DuplicateBadge]
        let duplicateCount: Int
        fileprivate let searchKey: String
    }

    let id = UUID()
    let url: URL
    @Published var phase = Phase.reading
    @Published private(set) var preview: BackupPreview?
    @Published private(set) var rows: [Row] = []
    /// Rows passing the filter and search, recomputed only when either changes.
    @Published private(set) var visibleRows: [Row] = []
    @Published var included = Set<String>()
    @Published var filter = Filter.all { didSet { if filter != oldValue { refilter() } } }
    @Published var search = "" { didSet { if search != oldValue { refilter() } } }
    /// The destination folder; nil is the repository root.
    @Published var folderID: String?
    @Published var failure: String?
    /// "This library's backup", "A backup of another library", …
    @Published private(set) var origin = ""
    private(set) var counts: [Filter: Int] = [:]
    var task: Task<Void, Never>?

    init(url: URL, folderID: String?) { self.url = url; self.folderID = folderID }

    /// Nothing starts checked: restoring is a deliberate choice of records.
    func load(_ preview: BackupPreview, libraryID: String?, place: (RecordSummary) -> String) {
        self.preview = preview
        rows = preview.records.map { Self.row($0, place: place) }
        counts = Dictionary(uniqueKeysWithValues: Filter.allCases.map { filter in (filter, rows.filter(filter.includes).count) })
        let trash = preview.records.filter(\.inTrash).count
        let source: String
        switch preview.sourceLibraryID {
        case nil: source = "A backup made before SeqDeck recorded library identities"
        case libraryID?: source = "A backup of this library"
        default: source = "A backup of another SeqDeck library"
        }
        origin = source + " · " + AppModel.recordCount(rows.count) + (trash > 0 ? " (\(trash.formatted()) in Trash)" : "")
        included = []
        refilter()
        phase = .ready
    }

    /// The checked records in backup order.
    var chosenIDs: [String] { rows.filter { included.contains($0.id) }.map(\.id) }

    func count(_ filter: Filter) -> Int { counts[filter] ?? 0 }

    private func refilter() {
        let needle = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        visibleRows = rows.filter { filter.includes($0) && (needle.isEmpty || $0.searchKey.contains(needle)) }
    }

    static func statusText(_ status: BackupRecordStatus) -> String {
        switch status {
        case .missing: return "Missing from the library"
        case .identical: return "Identical to the library"
        case .localIsNewer: return "Library has newer changes"
        case .diverged: return "Changed differently in the library"
        }
    }

    static func statusHelp(_ status: BackupRecordStatus) -> String {
        switch status {
        case .missing: return "This record is not in the library or its Trash. Restoring brings it back as a new record."
        case .identical: return "The library’s record has the same current content. Restoring adds a second, independent copy."
        case .localIsNewer: return "The library’s record changed after this backup; the backed-up version is still in its Record History."
        case .diverged: return "The library’s record history does not contain the backed-up content, for example after restoring another backup."
        }
    }

    static func statusColor(_ status: BackupRecordStatus) -> Color {
        switch status {
        case .missing: return .teal
        case .identical: return .secondary
        case .localIsNewer: return .blue
        case .diverged: return .orange
        }
    }

    static func row(_ record: BackupPreview.Record, place: (RecordSummary) -> String) -> Row {
        let folder = record.isScratch ? "Scratchpad" : record.folderPath
        return Row(id: record.id, name: record.name, circular: record.topology == .circular, length: "\(record.length.formatted()) bp",
                   topology: record.topology == .unknown ? "Unknown" : record.topology.rawValue.capitalized,
                   features: record.featureCount.formatted(), versions: record.versionCount.formatted(), status: record.status,
                   place: "In the backup: \(folder)" + (record.inTrash ? " · in Trash" : ""), inTrash: record.inTrash,
                   hasNotes: record.notes != nil, badges: DuplicateBadge.badges(record.duplicates, place: place),
                   duplicateCount: record.duplicates.count, searchKey: (record.name + " " + folder).lowercased())
    }
}

extension AppModel {
    /// Repository ▸ Restore Records from Backup…: opens at the newest backup.
    func promptRestoreRecords() {
        guard canMutate, importReviewPending == nil, !importPresentationBlocked else { NSSound.beep(); return }
        try? FileManager.default.createDirectory(at: backupDirectory, withIntermediateDirectories: true)
        let panel = NSOpenPanel()
        panel.title = "Restore Records from Backup"
        panel.message = "Choose a SeqDeck backup, then pick the records to copy back. The current library is not replaced."
        panel.prompt = "Preview"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        // A file URL opens its folder with that file selected.
        panel.directoryURL = lastBackup?.url ?? backupDirectory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        previewBackupRecords(at: url)
    }

    /// Shows the sheet at once and reads the backup's records from a private copy off the main actor.
    func previewBackupRecords(at url: URL) {
        guard let repository, backupRecordRestore == nil else { return }
        let session = BackupRecordRestoreSession(url: url, folderID: inScratchpad ? nil : importDestination)
        backupRecordRestore = session
        session.task = Task { [weak self, weak session] in
            do {
                let preview = try await repository.previewBackup(at: url)
                let identity = try? await repository.libraryIdentity()
                guard !Task.isCancelled, let self, let session, self.backupRecordRestore === session else { return }
                session.load(preview, libraryID: identity) { self.placementPath($0) }
            } catch {
                guard !Task.isCancelled, let self, let session, self.backupRecordRestore === session else { return }
                session.phase = .failed(error.localizedDescription)
            }
        }
    }

    /// Restores the checked records as new linked records in one transaction, then selects and
    /// opens them. Library Undo moves them to Trash.
    func commitBackupRecordRestore(_ session: BackupRecordRestoreSession) async {
        let chosen = session.chosenIDs
        guard backupRecordRestore === session, let preview = session.preview, let repository, canMutate, !chosen.isEmpty else { return }
        session.phase = .restoring
        session.failure = nil
        busy = true
        defer { busy = false }
        let ids: [String]
        do {
            ids = try await repository.restoreRecords(from: preview, recordIDs: chosen, folderID: session.folderID)
        } catch {
            session.failure = "Nothing was restored. " + error.localizedDescription
            session.phase = .ready
            return
        }
        if let placements = try? await repository.recordPlacements(ids: ids) {
            libraryUndo.record(LibraryChange.creation(LibraryChange.backupRecordsRestoreTitle, placements: placements))
        }
        let numbers = Dictionary(uniqueKeysWithValues: preview.records.map { ($0.id, $0.versionCount) })
        rememberBackupRestoreOrigins(zip(ids, chosen).map { ($0, session.url.lastPathComponent, numbers[$1] ?? 1) })
        session.task = nil
        backupRecordRestore = nil
        message = "Restored \(Self.recordCount(ids.count)) from “\(session.url.lastPathComponent)” as new records in \(folderDisplayPath(session.folderID)) · Undo moves \(ids.count == 1 ? "it" : "them") to Trash"
        await revealCreatedRecords(ids, scratch: false, folderID: session.folderID)
    }

    func endBackupRecordRestore(_ session: BackupRecordRestoreSession) {
        guard session.phase != .restoring else { return }
        session.task?.cancel(); session.task = nil
        if backupRecordRestore === session { backupRecordRestore = nil }
        flushPendingOpens()
    }

    // MARK: Restore origins for Record History

    /// The `backup_restore` link names the backup by checksum only; its file name and the restored
    /// version number are remembered per library for display. Losing them loses only the label.
    private var backupRestoreOriginsKey: String { "backupRestoreOrigins:" + databaseURL.standardizedFileURL.path }

    func rememberBackupRestoreOrigins(_ entries: [(id: String, file: String, version: Int)]) {
        var stored = libraryPreferences.dictionary(forKey: backupRestoreOriginsKey) as? [String: String] ?? [:]
        for entry in entries { stored[entry.id] = "\(entry.version)|\(entry.file)" }
        libraryPreferences.set(stored, forKey: backupRestoreOriginsKey)
    }

    func backupRestoreOrigin(recordID: String) -> (file: String, version: Int)? {
        guard let value = (libraryPreferences.dictionary(forKey: backupRestoreOriginsKey) as? [String: String])?[recordID],
              let bar = value.firstIndex(of: "|"), let version = Int(value[..<bar]) else { return nil }
        return (String(value[value.index(after: bar)...]), version)
    }
}

struct BackupRecordRestoreSheet: View {
    @ObservedObject var model: AppModel
    @ObservedObject var session: BackupRecordRestoreSession
    private let lengthWidth = 96.0, topologyWidth = 76.0, featuresWidth = 64.0, versionsWidth = 64.0

    var body: some View {
        VStack(spacing: 0) {
            header.padding(.horizontal, 18).padding(.vertical, 14)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer.padding(.horizontal, 18).padding(.vertical, 12)
        }
        .frame(minWidth: 760, idealWidth: 880, maxWidth: .infinity, minHeight: 460, idealHeight: 600, maxHeight: .infinity)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "clock.arrow.circlepath").font(.system(size: 26)).foregroundStyle(.teal)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Restore Records from Backup").font(.headline)
                    Text(session.url.lastPathComponent).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(session.url.path)
                }
                if !session.origin.isEmpty { Text(session.origin).font(.callout).foregroundStyle(.secondary) }
                Text("Checked records are copied into this library as new records, each with its full history and a note of this backup. The current library is not replaced, and nothing in it is changed or deleted.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder private var content: some View {
        switch session.phase {
        case .reading:
            VStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Reading a private copy of the backup…").foregroundStyle(.secondary)
                Text("The backup is validated as a whole-library restore would; it is never opened for writing or changed.")
                    .font(.caption).foregroundStyle(.tertiary).multilineTextAlignment(.center).frame(maxWidth: 440)
            }
        case .failed(let message):
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle").font(.title).foregroundStyle(.orange)
                Text("SeqDeck could not read this backup.").font(.headline)
                Text(message).foregroundStyle(.secondary).multilineTextAlignment(.center).textSelection(.enabled).frame(maxWidth: 480)
                Text("Nothing was restored, and the file was not changed.").font(.caption).foregroundStyle(.tertiary)
            }.padding()
        case .ready, .restoring:
            VStack(spacing: 0) {
                toolbar.padding(.horizontal, 18).padding(.vertical, 8)
                Divider()
                columnHeader.padding(.horizontal, 18).padding(.vertical, 6)
                Divider()
                List(session.visibleRows) { row in rowView(row) }
                    .listStyle(.inset)
                    .disabled(session.phase == .restoring)
                    .overlay {
                        if session.visibleRows.isEmpty {
                            Text(session.rows.isEmpty ? "This backup has no records." : "No records match.").foregroundStyle(.secondary)
                        }
                    }
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Picker("Show", selection: $session.filter) {
                ForEach(BackupRecordRestoreSession.Filter.allCases) { filter in
                    Text("\(filter.rawValue) (\(session.count(filter).formatted()))").tag(filter)
                }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            Spacer(minLength: 8)
            TextField("Filter by name or folder", text: $session.search).textFieldStyle(.roundedBorder).frame(maxWidth: 220)
            Button("Check Missing") {
                session.included.formUnion(session.rows.filter { $0.status == .missing }.map(\.id))
            }
            .disabled(session.count(.missing) == 0 || session.phase != .ready)
            .help("Checks every record that is not in the library or its Trash")
        }
    }

    private var columnHeader: some View {
        let visible = Set(session.visibleRows.map(\.id))
        return HStack(spacing: 10) {
            Toggle("Check all shown", isOn: Binding(get: { !visible.isEmpty && visible.isSubset(of: session.included) },
                                                    set: { on in if on { session.included.formUnion(visible) } else { session.included.subtract(visible) } }))
                .toggleStyle(.checkbox).labelsHidden().help("Check or uncheck every record shown")
                .disabled(visible.isEmpty || session.phase == .restoring)
            Text("Record").frame(maxWidth: .infinity, alignment: .leading)
            Text("Length").frame(width: lengthWidth, alignment: .trailing)
            Text("Topology").frame(width: topologyWidth, alignment: .leading)
            Text("Features").frame(width: featuresWidth, alignment: .trailing)
            Text("Versions").frame(width: versionsWidth, alignment: .trailing)
        }.font(.caption.weight(.medium)).foregroundStyle(.secondary)
    }

    private func rowView(_ row: BackupRecordRestoreSession.Row) -> some View {
        let on = session.included.contains(row.id)
        let color = BackupRecordRestoreSession.statusColor(row.status)
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Toggle("Restore \(row.name)", isOn: Binding(get: { session.included.contains(row.id) }, set: { include(row.id, $0) }))
                .toggleStyle(.checkbox).labelsHidden()
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: row.circular ? "circle.dashed" : "line.3.horizontal").foregroundStyle(.teal)
                    Text(row.name).lineLimit(1).truncationMode(.middle).foregroundStyle(on ? .primary : .secondary).help(row.name)
                    if row.hasNotes { Image(systemName: "note.text").foregroundStyle(.secondary).help("Has notes") }
                    if row.inTrash { Image(systemName: "trash").foregroundStyle(.secondary).help("In Trash in the backup; it is restored as a live record") }
                }
                HStack(spacing: 6) {
                    Text(BackupRecordRestoreSession.statusText(row.status))
                        .padding(.horizontal, 7).padding(.vertical, 1)
                        .foregroundStyle(color).background(color.opacity(0.13), in: Capsule())
                        .help(BackupRecordRestoreSession.statusHelp(row.status))
                    Text(row.place).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(row.place)
                }.font(.caption)
                if !row.badges.isEmpty { DuplicateBadgeLine(badges: row.badges, count: row.duplicateCount) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(row.length).monospacedDigit().frame(width: lengthWidth, alignment: .trailing).foregroundStyle(.secondary)
            Text(row.topology).frame(width: topologyWidth, alignment: .leading).foregroundStyle(.secondary)
            Text(row.features).monospacedDigit().frame(width: featuresWidth, alignment: .trailing).foregroundStyle(.secondary)
            Text(row.versions).monospacedDigit().frame(width: versionsWidth, alignment: .trailing).foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .contextMenu {
            Button(on ? "Uncheck" : "Check") { include(row.id, !on) }
            Button("Check Only This Record") { session.included = [row.id] }
            Divider()
            Button("Copy Name") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(row.name, forType: .string) }
        }
    }

    private var footer: some View {
        let count = session.included.count, ready = session.phase == .ready
        return VStack(alignment: .leading, spacing: 10) {
            if let failure = session.failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                Text("Destination")
                FolderDestinationPicker(model: model, folderID: $session.folderID).labelsHidden().frame(maxWidth: 300, alignment: .leading)
                    .disabled(session.phase == .restoring)
                Text("Undo moves restored records to Trash.").font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
            HStack(spacing: 10) {
                if session.phase == .restoring { ProgressView().controlSize(.small); Text("Restoring…").foregroundStyle(.secondary) }
                Spacer()
                if ready || session.phase == .restoring {
                    Text("\(count.formatted()) of \(session.rows.count.formatted()) checked").foregroundStyle(.secondary).monospacedDigit()
                }
                Button("Cancel") { model.endBackupRecordRestore(session) }
                    .keyboardShortcut(.cancelAction).disabled(session.phase == .restoring)
                Button("Restore as New Records") { Task { await model.commitBackupRecordRestore(session) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!ready || count == 0 || !model.canMutate)
            }
        }
    }

    private func include(_ id: String, _ on: Bool) {
        if on { session.included.insert(id) } else { session.included.remove(id) }
    }
}

/// Repository ▸ Restore Records from Backup….
struct RestoreRecordsMenuItem: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Button("Restore Records from Backup…") { model.promptRestoreRecords() }
            .disabled(!model.canMutate || model.bundleExchangePresented)
    }
}
