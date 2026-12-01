import SwiftUI
import SeqDeckCore

struct RecordHistoryRequest: Identifiable {
    let id = UUID()
    let recordID: String
    /// Folder and source for read-only snapshots; their content comes from each version.
    let placement: RecordSummary
}

/// Record-panel sheets, attached once at window level.
struct RecordPanelSheets: ViewModifier {
    @ObservedObject var model: AppModel
    func body(content: Content) -> some View {
        content
            .sheet(item: $model.recordHistory) { request in RecordHistorySheet(model: model, request: request) }
            .sheet(item: $model.libraryAnnotation, onDismiss: { model.cancelLibraryAnnotation() }) { run in LibraryAnnotationSheet(model: model, run: run) }
    }
}

extension AppModel {
    func showRecordHistory(_ id: String? = nil) {
        guard repository != nil, !busy, let id = id ?? activeID, !isScratchTab(id), let record = tabs.first(where: { $0.id == id }) else { return }
        if activeID != id { activeID = id }
        recordHistory = RecordHistoryRequest(recordID: id, placement: record.summary)
    }

    /// Appends the content of `source` as a new current version; no version is deleted.
    /// The repository clears this record's annotation Undo history. Reloads like any
    /// annotation change (tab, canvases, comparison, library).
    @discardableResult func restoreVersion(recordID: String, source: VersionSummary, expectedCurrentVersionID: String) async throws -> String {
        guard canMutate, dnaDraft?.recordID != recordID, let repository else { throw SeqDeckError.message("SeqDeck is busy. Try again in a moment; nothing was changed.") }
        busy = true
        defer { busy = false }
        let length = tabs.first { $0.id == recordID }?.summary.length
        let id = try await repository.restoreVersion(recordID: recordID, versionID: source.id, expectedCurrentVersionID: expectedCurrentVersionID)
        do {
            try await annotationsChanged(recordID: recordID, selectedID: nil)
            if tabs.first(where: { $0.id == recordID })?.summary.length != length, var state = inspectionStates[recordID] {
                state.coordinates.clear()
                storeInspection(state, for: recordID)
            }
            message = "Restored version \(source.number) as a new version · annotation Undo history cleared"
        } catch { self.error = error.localizedDescription }
        return id
    }
}

struct HistorySnapshot: Identifiable {
    var id: String { version.id }
    let version: RecordVersion
    let record: DNARecord
    let change: String
}

/// Version list, diffs and restore for one record. Payloads load on the repository
/// actor and diffs are computed off the main thread; a few payloads are cached.
@MainActor final class RecordHistoryState: ObservableObject {
    enum Comparison {
        case loading, current, failed(String)
        case first(VersionSummary)
        case ready(VersionDiff, caption: String)
    }
    @Published var summaries: [VersionSummary] = [] // newest first
    @Published var selectedID: String?
    @Published var compareToCurrent = false
    @Published var comparison = Comparison.loading
    /// The shown comparison belongs to an earlier selection while a new one loads.
    @Published var pending = false
    @Published var loaded = false
    @Published var listError: String?
    @Published var actionError: String?
    @Published var restoring = false
    @Published var snapshot: HistorySnapshot?
    /// Where a duplicated record came from (its version 1's origin link).
    @Published var duplicateOrigin: String?
    /// "Restored from backup “file”, version N" (BundleExchange.swift).
    @Published var restoreOrigin: String?
    /// Complete-content checksums of loaded payloads, to recognize no-op restores.
    @Published private(set) var contentSHA256: [String: String] = [:]
    private var payloads: [String: RecordVersion] = [:]
    private var task: Task<Void, Never>?
    private var generation = 0
    let recordID: String
    let repository: Repository?

    init(recordID: String, repository: Repository?) { self.recordID = recordID; self.repository = repository }

    var current: VersionSummary? { summaries.first }
    var selected: VersionSummary? { summaries.first { $0.id == selectedID } }
    var selectedMatchesCurrent: Bool {
        guard let selected, let current, let a = contentSHA256[selected.id] else { return false }
        return a == contentSHA256[current.id]
    }

    func label(_ summary: VersionSummary) -> String {
        switch summary.kind {
        case .imported: return "Imported"
        case .migration: return "Migrated"
        case .rename: return "Renamed"
        case .annotation: return "Annotations edited"
        case .undo: return "Undo"
        case .redo: return "Redo"
        case .restore:
            guard let origin = summary.originVersionID.flatMap({ id in summaries.first { $0.id == id } }) else { return "Restored" }
            return "Restored from version \(origin.number)"
        case .duplicate: return duplicateOrigin ?? "Duplicated"
        case .bundleImport: return "Imported from a SeqDeck bundle"
        case .notes: return "Notes edited"
        case .setTopology: return "Topology set"
        case .setOrigin: return "Origin set"
        case .reverseComplement: return "Reverse complemented"
        case .dnaEdit: return "DNA edited"
        case .paste: return "Pasted"
        case .acceptChanges: return "Changes accepted"
        }
    }

    func reload(select id: String? = nil) async {
        guard let repository else { listError = "The repository is not open."; loaded = true; return }
        do {
            summaries = try await repository.versionSummaries(recordID: recordID).reversed()
            listError = nil
            let previous = selectedID, keep = id ?? selectedID
            selectedID = summaries.contains { $0.id == keep } ? keep : summaries.first?.id
            // A changed selection compares through the sheet's onChange.
            if selectedID == previous { compare() }
            if let current { _ = try? await payload(current.id) }
        } catch { listError = error.localizedDescription }
        loaded = true
    }

    func compare() {
        task?.cancel()
        generation += 1
        let generation = generation
        guard let selected, let current else { pending = false; comparison = .loading; return }
        let older: VersionSummary, newer: VersionSummary, caption: String
        if compareToCurrent {
            guard selected.id != current.id else { pending = false; comparison = .current; return }
            older = selected; newer = current
            caption = "Changes from version \(selected.number) to the current version (\(current.number))"
        } else {
            guard let previous = summaries.first(where: { $0.number == selected.number - 1 }) else { pending = false; comparison = .first(selected); return }
            older = previous; newer = selected
            caption = "Changes from version \(previous.number) to version \(selected.number)"
        }
        pending = true
        task = Task { [weak self] in
            // Fast loads swap the result in place; only slow ones show a spinner.
            let spinner = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, let self, self.generation == generation else { return }
                self.comparison = .loading
            }
            defer { spinner.cancel() }
            guard let self else { return }
            do {
                let old = try await self.payload(older.id), new = try await self.payload(newer.id)
                try Task.checkCancellation()
                let worker = Task.detached(priority: .userInitiated) { try VersionDiff.compareCancellable(old.content, new.content) }
                let diff = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                guard !Task.isCancelled, self.generation == generation else { return }
                self.pending = false
                self.comparison = .ready(diff, caption: caption)
            } catch {
                guard self.generation == generation else { return }
                self.pending = false
                self.comparison = .failed(error.localizedDescription)
            }
        }
    }

    func cancelComparison() {
        task?.cancel(); task = nil
        generation += 1
        pending = false
    }

    private func payload(_ id: String) async throws -> RecordVersion {
        if let cached = payloads[id] { return cached }
        guard let repository else { throw SeqDeckError.message("The repository is not open.") }
        let version = try await repository.version(id: id)
        // Payloads carry full DNA; keep only a handful, always including the current one.
        if payloads.count >= 5, let evict = payloads.keys.first(where: { $0 != current?.id }) { payloads[evict] = nil }
        payloads[id] = version
        contentSHA256[id] = version.contentSHA256
        return version
    }

    func openSnapshot(placement: RecordSummary) {
        guard let selected else { return }
        let change = label(selected)
        Task {
            do {
                let version = try await payload(selected.id)
                snapshot = HistorySnapshot(version: version, record: version.displayRecord(placement: placement), change: change)
            } catch { actionError = error.localizedDescription }
        }
    }

    func restore(model: AppModel) async {
        guard let selected, let current else { return }
        restoring = true
        actionError = nil
        defer { restoring = false }
        do {
            let id = try await model.restoreVersion(recordID: recordID, source: selected, expectedCurrentVersionID: current.id)
            compareToCurrent = false
            await reload(select: id)
        } catch {
            actionError = "Version \(selected.number) was not restored. " + error.localizedDescription
            await reload()
        }
    }
}

struct RecordHistorySheet: View {
    @ObservedObject var model: AppModel
    let request: RecordHistoryRequest
    @StateObject private var state: RecordHistoryState
    @State private var confirmRestore = false
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, request: RecordHistoryRequest) {
        self.model = model
        self.request = request
        _state = StateObject(wrappedValue: RecordHistoryState(recordID: request.recordID, repository: model.repository))
    }

    private var record: DNARecord? { model.tabs.first { $0.id == request.recordID } }
    /// Why Restore is unavailable for a version, or nil when it can run.
    private func restoreBlocked(_ id: String?) -> String? {
        guard let id, state.summaries.contains(where: { $0.id == id }) else { return "Select a version to restore." }
        if (record?.summary ?? request.placement).deletedAt != nil { return "Restore the record from Trash before restoring a version." }
        if id == state.current?.id { return "This is the current version." }
        if id == state.selectedID && state.selectedMatchesCurrent { return "Same content as the current version." }
        if state.restoring || !model.canMutate { return "SeqDeck is busy." }
        return nil
    }
    private var restoreBlocked: String? { restoreBlocked(state.selectedID) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Record History").font(.headline)
                Text(record?.summary.name ?? request.placement.name).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer()
                if state.loaded { Text("\(state.summaries.count) version\(state.summaries.count == 1 ? "" : "s") · newest first").font(.caption).foregroundStyle(.secondary) }
            }.padding(.horizontal, 16).padding(.top, 12).padding(.bottom, state.restoreOrigin == nil ? 12 : 4)
            if let origin = state.restoreOrigin {
                Label(origin, systemImage: "clock.arrow.circlepath").font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.bottom, 10)
            }
            Divider()
            versionTable.frame(height: 210)
            Divider()
            comparisonPanel.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer.padding(.horizontal, 16).padding(.vertical, 12)
        }
        .frame(minWidth: 780, idealWidth: 880, minHeight: 560, idealHeight: 660)
        .task { await state.reload(); await state.loadOrigin(); await state.loadExchangeOrigin(model: model) }
        .onDisappear { state.cancelComparison() }
        .onChange(of: state.selectedID) { _, _ in state.actionError = nil; state.compare() }
        .onChange(of: state.compareToCurrent) { _, _ in state.compare() }
        .sheet(item: $state.snapshot) { snapshot in RecordSnapshotView(snapshot: snapshot) }
        .alert(restoreTitle, isPresented: $confirmRestore) {
            Button("Restore as Version \((state.current?.number ?? 0) + 1)") { Task { await state.restore(model: model) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text(restoreMessage) }
    }

    private var restoreTitle: String { "Restore version \(state.selected?.number ?? 0) as a new version?" }
    private var restoreMessage: String {
        let count = state.current?.number ?? 0
        return "SeqDeck will add version \(count + 1) with the name, sequence, topology, metadata, notes and features of version \(state.selected?.number ?? 0). "
            + "Nothing is deleted: all \(count) existing versions stay in this history. This record's annotation Undo history will be cleared."
    }

    private var versionTable: some View {
        Table(state.summaries, selection: $state.selectedID) {
            TableColumn("Version") { summary in
                HStack(spacing: 6) {
                    Text("\(summary.number)").monospacedDigit()
                    if summary.id == state.current?.id {
                        Text("Current").font(.caption2.weight(.semibold)).foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 5).padding(.vertical, 1).background(Color.accentColor.opacity(0.14), in: Capsule())
                    }
                }
            }.width(min: 70, ideal: 90)
            TableColumn("Change") { summary in Text(state.label(summary)).lineLimit(1).help(state.label(summary)) }.width(min: 120, ideal: 170)
            TableColumn("Saved") { summary in Text(DisplayDate.short(summary.createdAt)).foregroundStyle(.secondary) }.width(min: 120, ideal: 165)
            TableColumn("Name") { summary in Text(summary.name).lineLimit(1).help(summary.name) }.width(min: 100, ideal: 190)
            TableColumn("Length") { summary in Text("\(summary.length.formatted()) bp").monospacedDigit().foregroundStyle(.secondary) }.width(min: 70, ideal: 90)
            TableColumn("Features") { summary in Text(summary.featureCount.formatted()).monospacedDigit().foregroundStyle(.secondary) }.width(min: 55, ideal: 65)
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if ids.count == 1 {
                Button("View Snapshot") { state.selectedID = ids.first; state.openSnapshot(placement: record?.summary ?? request.placement) }
                Button("Restore as New Version…") { state.selectedID = ids.first; confirmRestore = true }.disabled(restoreBlocked(ids.first) != nil)
            }
        } primaryAction: { ids in
            if ids.count == 1 { state.selectedID = ids.first; state.openSnapshot(placement: record?.summary ?? request.placement) }
        }
        .overlay {
            if !state.loaded { ProgressView().controlSize(.small) }
            else if let error = state.listError { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).padding() }
        }
    }

    private var comparisonPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                if let selected = state.selected {
                    Text("Version \(selected.number) · \(state.label(selected))").font(.headline).lineLimit(1)
                    Text(DisplayDate.short(selected.createdAt)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Text("Compare with").foregroundStyle(.secondary)
                Picker("Compare with", selection: $state.compareToCurrent) {
                    Text("Previous Version").tag(false)
                    Text("Current Version").tag(true)
                }.pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.small)
            }.padding(.horizontal, 16).padding(.vertical, 10)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) { comparisonContent }
                    .padding(.horizontal, 16).padding(.bottom, 14).frame(maxWidth: .infinity, alignment: .leading)
            }.opacity(state.pending ? 0.55 : 1)
        }
    }

    @ViewBuilder private var comparisonContent: some View {
        switch state.comparison {
        case .loading:
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Loading versions…").foregroundStyle(.secondary) }
        case .current:
            Text("This is the current version. Select an earlier version to see what has changed since.").foregroundStyle(.secondary)
        case .first(let summary):
            Text(summary.kind == .migration
                 ? "Version 1 is the baseline SeqDeck recorded when this library was upgraded. Earlier changes were not recorded."
                 : summary.kind == .duplicate || summary.kind == .bundleImport
                 ? "Version 1 is a copy: \(state.label(summary)). There is no earlier version of this record to compare."
                 : "Version 1 is the record as imported. There is no earlier version to compare.").foregroundStyle(.secondary)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
        case .ready(let diff, let caption):
            Text(caption).font(.caption).foregroundStyle(.secondary)
            if diff.isEmpty { Text("No differences: the content of both versions is identical.") }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                flag("Name", diff.name.map { "“\($0.old)” → “\($0.new)”" })
                flag("Topology", diff.topology.map { "\($0.old.rawValue.capitalized) → \($0.new.rawValue.capitalized)" })
                flag("Length", diff.length.map { "\($0.old.formatted()) bp → \($0.new.formatted()) bp" })
                flag("DNA", diff.dnaChanged ? "Changed" : nil)
                flag("Metadata", diff.metadataChanged ? "Changed" : nil)
                flag("Notes", diff.notes.map(NotesChangeView.summary))
            }
            if let notes = diff.notes { NotesChangeView(old: notes.old, new: notes.new) }
            HStack(spacing: 8) {
                Text("FEATURES").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                Text(Self.featureCounts(diff.features)).font(.caption).foregroundStyle(.secondary)
            }.padding(.top, 6)
            ForEach(diff.features) { change in FeatureChangeRow(change: change) }
        }
    }

    private func flag(_ title: String, _ change: String?) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            if let change {
                Text(change).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Unchanged").foregroundStyle(.tertiary)
            }
        }
    }

    static func featureCounts(_ changes: [VersionDiff.FeatureChange]) -> String {
        guard !changes.isEmpty else { return "No feature changes" }
        return VersionDiff.FeatureChange.Kind.allOrdered.compactMap { kind in
            let count = changes.filter { $0.kind == kind }.count
            return count == 0 ? nil : "\(count.formatted()) \(kind.rawValue.lowercased())"
        }.joined(separator: " · ")
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button("View Snapshot") { state.openSnapshot(placement: record?.summary ?? request.placement) }
                .disabled(state.selected == nil).help("Open this version read-only: map and feature list")
            Button("Restore as New Version…") { confirmRestore = true }.disabled(restoreBlocked != nil)
                .help(restoreBlocked ?? "Append this version's content as the new current version")
            if let error = state.actionError {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.red).lineLimit(2).help(error)
            } else if state.selected != nil, let reason = restoreBlocked {
                Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if state.restoring { ProgressView().controlSize(.small) }
            Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
        }
    }
}

private extension VersionDiff.FeatureChange.Kind {
    static let allOrdered: [Self] = [.added, .removed, .changed]
}

private struct FeatureChangeRow: View {
    let change: VersionDiff.FeatureChange
    var body: some View {
        let (symbol, color): (String, Color) = {
            switch change.kind {
            case .added: return ("plus.circle.fill", .green)
            case .removed: return ("minus.circle.fill", .red)
            case .changed: return ("pencil.circle.fill", .orange)
            }
        }()
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(color).accessibilityLabel(change.kind.rawValue)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(change.kind.rawValue).font(.caption.weight(.semibold)).foregroundStyle(color)
                    Text(change.label).fontWeight(.medium).lineLimit(1)
                    Text(change.type).foregroundStyle(.secondary).lineLimit(1)
                }
                ForEach(Array(change.details.enumerated()), id: \.offset) { _, detail in
                    Text(detail).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// A historical version, read-only: its map and feature list. No editing actions exist here.
struct RecordSnapshotView: View {
    let snapshot: HistorySnapshot
    @State private var rows: [FeatureTablePanel.FeatureRow] = []
    @State private var selectedFeature: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let record = snapshot.record
        let circular = record.topology == .circular
        let feature = selectedFeature.flatMap { id in record.features.first { $0.id == id } }
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label("Version \(snapshot.version.number) · read-only", systemImage: "lock.fill").font(.headline)
                    Text(record.summary.name).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Spacer()
                }
                Text("\(snapshot.change) · saved \(DisplayDate.short(snapshot.version.createdAt)) · \(record.summary.length.formatted()) bp · "
                     + "\(record.topology.rawValue.capitalized) · \(record.features.count.formatted()) feature\(record.features.count == 1 ? "" : "s")")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(.horizontal, 16).padding(.vertical, 12)
            Divider()
            MoleculeMapView(record: record, mode: circular ? .plasmid : .linear, selectedFeatureID: selectedFeature, selectedBases: nil,
                            selection: feature.map { SequenceSelection(feature: $0, length: record.summary.length, circular: circular) },
                            selectedFragment: nil, sites: [], selectedSite: nil,
                            onFeature: { selectedFeature = $0 }, onSite: { _ in }, onInterval: { _ in })
                .frame(minHeight: 260)
            Divider()
            Table(rows, selection: $selectedFeature) {
                TableColumn("Name") { row in Text(row.name).lineLimit(1).help(row.name) }.width(min: 120, ideal: 200)
                TableColumn("Type") { row in Text(row.type).foregroundStyle(.secondary) }.width(min: 70, ideal: 100)
                TableColumn("Start") { row in Text(row.drawable ? row.start.formatted() : "—").monospacedDigit() }.width(min: 60, ideal: 75)
                TableColumn("End") { row in Text(row.drawable ? row.end.formatted() : "—").monospacedDigit() }.width(min: 60, ideal: 75)
                TableColumn("Length") { row in Text(row.drawable ? "\(row.length.formatted()) bp" : "—").monospacedDigit().foregroundStyle(.secondary) }.width(min: 70, ideal: 85)
                TableColumn("Strand") { row in Text(row.strand).foregroundStyle(.secondary) }.width(min: 50, ideal: 60)
                TableColumn("Location") { row in Text(row.location).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).help(row.location) }.width(min: 100, ideal: 220)
            }.frame(minHeight: 160)
            Divider()
            HStack {
                Text("Read-only. To make this version current, use Restore as New Version… in Record History.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(.horizontal, 16).padding(.vertical, 12)
        }
        .frame(minWidth: 760, idealWidth: 900, minHeight: 560, idealHeight: 640)
        .task(id: snapshot.id) {
            let record = snapshot.record
            let worker = Task.detached(priority: .userInitiated) { FeatureTablePanel.rows(for: record) }
            let value = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
            guard !Task.isCancelled else { return }
            rows = value
        }
    }
}
