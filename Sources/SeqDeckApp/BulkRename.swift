import SwiftUI
import SeqDeckCore

struct BulkRenameRequest: Identifiable {
    let id = UUID()
    /// Display order; Number Sequentially counts in this order.
    let records: [(id: String, name: String)]
}

extension AppModel {
    /// Selected records in table order.
    func promptBulkRename(_ ids: Set<String>) {
        guard canMutate, !ids.isEmpty else { return }
        let rows = records.filter { ids.contains($0.id) }.map { (id: $0.id, name: $0.name) }
        guard !rows.isEmpty else { return }
        bulkRename = BulkRenameRequest(records: rows)
    }

    /// One atomic rename of every changed row: a single Undo step. Returns an error
    /// message, or nil on success.
    func applyBulkRename(_ rows: [BulkRename.Row]) async -> String? {
        guard canMutate, repository != nil else { return "The library is busy. Try again in a moment." }
        if let problem = rows.compactMap(\.problem).first { return problem }
        let changed = rows.filter(\.changed).map(\.id)
        guard !changed.isEmpty else { return nil }
        var failure: String?
        await metadataMutation(ids: Set(changed)) { repository in
            do {
                let (before, after) = try BulkRename.placements(for: rows, current: try await repository.recordPlacements(ids: changed))
                try await repository.applyPlacements(after, expecting: before)
                // Names are re-read so Undo expects exactly what was stored.
                let stored = try await repository.recordPlacements(ids: after.map(\.id))
                libraryUndo.record(LibraryChange(name: LibraryChange.renameTitle(stored.count), before: before, after: stored))
                message = "Renamed \(stored.count) sequence\(stored.count == 1 ? "" : "s")"
            } catch { failure = error.localizedDescription }
        }
        return failure
    }
}

/// Bulk Rename… : find & replace, prefix/suffix or sequential numbering, with a live
/// preview. Duplicate names are allowed; records are identified by UUID.
struct BulkRenameSheet: View {
    enum Kind: String, CaseIterable, Identifiable {
        case replace = "Find & Replace", affix = "Add Prefix / Suffix", number = "Number Sequentially"
        var id: String { rawValue }
    }
    @ObservedObject var model: AppModel
    let request: BulkRenameRequest
    @Environment(\.dismiss) private var dismiss
    @State private var kind = Kind.replace
    @State private var find = ""
    @State private var replacement = ""
    @State private var caseSensitive = false
    @State private var prefix = ""
    @State private var suffix = ""
    @State private var base = ""
    @State private var start = 1
    @State private var digits = 3
    @State private var applying = false
    @State private var failure: String?

    private var mode: BulkRename.Mode {
        switch kind {
        case .replace: return .replace(find: find, with: replacement, caseSensitive: caseSensitive)
        case .affix: return .affix(prefix: prefix, suffix: suffix)
        case .number: return .number(base: base, start: start, digits: digits)
        }
    }

    var body: some View {
        let rows = BulkRename.preview(request.records, mode: mode)
        let changed = rows.filter(\.changed).count, invalid = rows.filter { $0.problem != nil }.count
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename \(request.records.count.formatted()) Sequence\(request.records.count == 1 ? "" : "s")").font(.headline)
            Picker("Mode", selection: $kind) { ForEach(Kind.allCases) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden()
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) { fields }
                .frame(minHeight: 56, alignment: .top)
            Table(rows) {
                TableColumn("Current Name") { row in
                    Text(row.old).lineLimit(1).foregroundStyle(row.changed ? .primary : .tertiary).help(row.old)
                }
                TableColumn("New Name") { row in
                    HStack(spacing: 5) {
                        if let problem = row.problem {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).help(problem)
                            Text(row.new.isEmpty ? problem : row.new).foregroundStyle(.red).lineLimit(1).help(problem)
                        } else {
                            Text(row.new).lineLimit(1).foregroundStyle(row.changed ? .primary : .tertiary).help(row.new)
                        }
                    }
                }
            }
            .frame(minHeight: 220)
            HStack {
                Group {
                    if let failure { Text(failure).foregroundStyle(.red).lineLimit(2).help(failure) }
                    else if invalid > 0 { Text("\(invalid) name\(invalid == 1 ? " has" : "s have") a problem. Review the marked rows.").foregroundStyle(.red) }
                    else { Text(changed == 0 ? "No names change yet." : "\(changed.formatted()) of \(rows.count.formatted()) names change · one Undo step").foregroundStyle(.secondary) }
                }.font(.callout)
                Spacer()
                if applying { ProgressView().controlSize(.small) }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Rename") { apply() }.keyboardShortcut(.defaultAction)
                    .disabled(changed == 0 || invalid > 0 || applying || !model.canMutate)
            }
        }
        .padding(20).frame(width: 640, height: 520)
        .onChange(of: mode) { _, _ in failure = nil }
    }

    @ViewBuilder private var fields: some View {
        switch kind {
        case .replace:
            GridRow { Text("Find").gridColumnAlignment(.trailing); TextField("Text to find", text: $find).textFieldStyle(.roundedBorder) }
            GridRow {
                Text("Replace with")
                HStack { TextField("Replacement (may be empty)", text: $replacement).textFieldStyle(.roundedBorder); Toggle("Match case", isOn: $caseSensitive).toggleStyle(.checkbox) }
            }
        case .affix:
            GridRow { Text("Prefix").gridColumnAlignment(.trailing); TextField("Added before each name", text: $prefix).textFieldStyle(.roundedBorder) }
            GridRow { Text("Suffix"); TextField("Added after each name", text: $suffix).textFieldStyle(.roundedBorder) }
        case .number:
            GridRow { Text("Base name").gridColumnAlignment(.trailing); TextField("For example, pLib-", text: $base).textFieldStyle(.roundedBorder) }
            GridRow {
                Text("Start at")
                HStack(spacing: 14) {
                    TextField("1", value: $start, format: .number).textFieldStyle(.roundedBorder).frame(width: 80)
                    Stepper("Digits: \(digits)", value: $digits, in: 1...BulkRename.maximumDigits).fixedSize()
                    Text("Numbers follow the table order.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func apply() {
        // Read the live draft when the default button fires, rather than a captured preview.
        let rows = BulkRename.preview(request.records, mode: mode)
        applying = true
        Task {
            let error = await model.applyBulkRename(rows)
            applying = false
            if let error { failure = error } else { dismiss() }
        }
    }
}
