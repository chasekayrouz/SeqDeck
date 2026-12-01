import SwiftUI
import SeqDeckCore

/// Every feature of the active record, including unresolved and hidden ones. Selecting a
/// row selects and reveals the feature on every view; double-click edits it.
struct FeatureTablePanel: View {
    @ObservedObject var model: AppModel
    let record: DNARecord
    let hidden: Set<String>
    @State private var rows: [FeatureRow] = []
    @State private var displayed: [FeatureRow] = []
    @State private var rowGeneration = 0
    @State private var search = ""
    @State private var sort = [KeyPathComparator(\FeatureRow.start)]
    @State private var selection = Set<String>()
    @State private var bulkRequest: FeatureBulkRequest?

    struct FeatureRow: Identifiable, Sendable {
        let id: String
        let name: String
        let type: String
        let location: String
        /// Sort keys; unresolved features sort last.
        let start: Int
        let end: Int
        let length: Int
        let strand: String
        let translation: String
        let drawable: Bool
    }

    private struct DisplayKey: Equatable {
        let generation: Int
        let search: String
        let sort: [KeyPathComparator<FeatureRow>]
    }
    nonisolated static func shownRows(_ rows: [FeatureRow], search: String, sort: [KeyPathComparator<FeatureRow>]) -> [FeatureRow] {
        let needle = search.trimmingCharacters(in: .whitespaces).lowercased()
        let matching = needle.isEmpty ? rows : rows.filter { "\($0.name) \($0.type) \($0.location)".lowercased().contains(needle) }
        return matching.sorted(using: sort)
    }

    private var canEdit: Bool {
        model.canEditAnnotation(record)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("FEATURES").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                Text("\(displayed.count) of \(rows.count)" + (hidden.isEmpty ? "" : " · \(hidden.count) hidden")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if !hidden.isEmpty { Button("Show All") { model.showAllFeatures() }.controlSize(.small) }
                if !selection.isEmpty {
                    Menu {
                        FeatureBulkMenu(model: model, record: record, ids: selection, request: $bulkRequest)
                    } label: { Text("\(selection.count) Selected") }
                        .menuStyle(.borderlessButton).fixedSize().controlSize(.small).help("Delete, recolor or retype the selected features")
                }
                TextField("Filter features", text: $search).textFieldStyle(.roundedBorder).controlSize(.small).frame(width: 190)
                Button { model.featureTableVisible = false } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).help("Close feature table (⌥⌘L)")
            }.padding(.horizontal, 12).frame(height: 32)
            Table(displayed, selection: $selection, sortOrder: $sort) {
                TableColumn("") { row in
                    Button { model.toggleHidden(row.id, currentlyHidden: hidden.contains(row.id)) } label: {
                        Image(systemName: hidden.contains(row.id) ? "eye.slash" : "eye").foregroundStyle(hidden.contains(row.id) ? .tertiary : .secondary)
                    }.buttonStyle(.borderless).help(hidden.contains(row.id) ? "Show on maps and sequence" : "Hide from maps and sequence")
                }.width(22)
                TableColumn("Name", value: \.name, comparator: .localizedStandard) { row in
                    Text(row.name).lineLimit(1).foregroundStyle(hidden.contains(row.id) ? .secondary : .primary).help(row.name)
                }.width(min: 120, ideal: 200)
                TableColumn("Type", value: \.type, comparator: .localizedStandard) { row in Text(row.type).foregroundStyle(.secondary) }.width(min: 70, ideal: 100)
                TableColumn("Start", value: \.start) { row in Text(row.drawable ? row.start.formatted() : "—").monospacedDigit() }.width(min: 60, ideal: 75)
                TableColumn("End", value: \.end) { row in Text(row.drawable ? row.end.formatted() : "—").monospacedDigit() }.width(min: 60, ideal: 75)
                TableColumn("Length", value: \.length) { row in Text(row.drawable ? "\(row.length.formatted()) bp" : "—").monospacedDigit().foregroundStyle(.secondary) }.width(min: 70, ideal: 85)
                TableColumn("Strand", value: \.strand) { row in Text(row.strand).foregroundStyle(.secondary) }.width(min: 50, ideal: 60)
                TableColumn("Translation", value: \.translation) { row in Text(row.translation).foregroundStyle(row.translation == "Differs" ? .orange : .secondary) }.width(min: 70, ideal: 90)
                TableColumn("Location", value: \.location) { row in Text(row.location).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).help(row.location) }.width(min: 100, ideal: 220)
            }
            .contextMenu(forSelectionType: String.self) { ids in
                if ids.count == 1, let id = ids.first {
                    Button("Edit…") { model.perform(.editFeature(id)) }.disabled(!canEdit)
                    Button("Delete") { model.perform(.deleteFeature(id)) }.disabled(!canEdit)
                    Button("Copy Sequence") { model.perform(.copyFeature(id, reverse: false)) }
                    Divider()
                }
                if !ids.isEmpty {
                    FeatureBulkMenu(model: model, record: record, ids: ids, request: $bulkRequest)
                    Divider()
                }
                Button(ids.allSatisfy { hidden.contains($0) } ? "Show" : "Hide") {
                    model.setHidden(ids, hidden: !ids.allSatisfy { hidden.contains($0) })
                }.disabled(ids.isEmpty)
            } primaryAction: { ids in if canEdit, ids.count == 1, let id = ids.first { model.perform(.editFeature(id)) } }
            // ⌫ deletes the table selection as one undoable step.
            .onDeleteCommand {
                guard canEdit, !selection.isEmpty else { return }
                if selection.count == 1, let id = selection.first { model.perform(.deleteFeature(id)) }
                else if !model.isScratchTab(record.id) { model.deleteFeatures(selection, recordID: record.id) }
            }
        }
        .sheet(item: $bulkRequest) { request in FeatureBulkSheet(model: model, record: record, request: request) }
        .task(id: record.id + (model.isScratchTab(record.id) ? String(model.canvasGeneration) : record.versionID)) {
            let snapshot = record
            let task = Task.detached(priority: .userInitiated) { Self.rows(for: snapshot) }
            let value = await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
            guard !Task.isCancelled else { return }
            rows = value
            rowGeneration += 1
            // Deleted features leave the selection.
            let ids = Set(value.map(\.id))
            if !selection.isSubset(of: ids) { selection.formIntersection(ids) }
        }
        .task(id: DisplayKey(generation: rowGeneration, search: search, sort: sort)) {
            let snapshot = rows, query = search, order = sort
            let worker = Task.detached(priority: .userInitiated) { Self.shownRows(snapshot, search: query, sort: order) }
            let value = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
            guard !Task.isCancelled else { return }
            displayed = value
        }
        .onChange(of: selection) { _, ids in
            model.featureTableSelection = ids
            if ids.count == 1, let id = ids.first, id != model.selectedFeatureID { model.chooseFeature(id, reveal: true) }
        }
        // The table follows the canvas: a feature selection selects its row; selecting
        // bases (no feature) clears the rows.
        .onChange(of: model.selectedFeatureID) { _, id in
            if let id { if !selection.contains(id) { selection = [id] } } else if !selection.isEmpty { selection = [] }
        }
    }

    nonisolated static func rows(for record: DNARecord) -> [FeatureRow] {
        let dna = Array(record.bases.utf8)
        return record.features.compactMap { feature -> FeatureRow? in
            guard !Task.isCancelled else { return nil }
            let segments = feature.location.segments
            let drawable = !segments.isEmpty
            let strands = Set(segments.map(\.strand))
            // Single-strand features report their reference-order ends, so an origin-spanning
            // join reads e.g. 5,501–100 rather than a misleading 1–6,000 hull.
            var ordered = segments
            if strands == [.reverse] { ordered.reverse() }
            let start = strands.count == 1 ? (ordered.first.map { $0.range.lowerBound + 1 } ?? Int.max) : (segments.map(\.range.lowerBound).min().map { $0 + 1 } ?? Int.max)
            let end = strands.count == 1 ? (ordered.last?.range.upperBound ?? Int.max) : (segments.map(\.range.upperBound).max() ?? Int.max)
            var status = ""
            if feature.type == "CDS" {
                if let translation = try? Translation.evaluateCancellable(feature, dna: dna) {
                    status = translation.derived == nil ? "Unavailable" : translation.disagrees ? "Differs" : translation.source == nil ? "Derived" : "Agrees"
                }
            }
            return FeatureRow(id: feature.id, name: feature.displayLabel, type: feature.type, location: feature.rawLocation,
                              start: start, end: end, length: segments.reduce(0) { $0 + $1.range.count },
                              strand: strands.count == 1 ? (strands.first == .forward ? "+" : "−") : (strands.isEmpty ? "—" : "±"),
                              translation: status, drawable: drawable)
        }
    }
}
