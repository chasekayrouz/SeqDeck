import SwiftUI
import SeqDeckCore

/// One editable segment row; coordinates stay text until validated.
struct SegmentRow: Identifiable, Equatable {
    let id = UUID()
    var start: String
    var end: String
    var reverse = false
    var partialStart = false
    var partialEnd = false
    init(start: String = "", end: String = "", reverse: Bool = false, partialStart: Bool = false, partialEnd: Bool = false) {
        self.start = start; self.end = end; self.reverse = reverse; self.partialStart = partialStart; self.partialEnd = partialEnd
    }
    init(_ draft: LocationSegmentDraft) {
        self.init(start: String(draft.start), end: String(draft.end), reverse: draft.reverse, partialStart: draft.partialStart, partialEnd: draft.partialEnd)
    }
    init(region: SequenceRegion, reverse: Bool = false) { self.init(start: String(region.start + 1), end: String(region.endInclusive + 1), reverse: reverse) }

    static func draft(_ rows: [SegmentRow], kind: LocationDraft.Kind) throws -> LocationDraft {
        func number(_ text: String, _ index: Int, _ name: String) throws -> Int {
            let cleaned = text.filter { !$0.isWhitespace && $0 != "," }
            guard let value = Int(cleaned) else {
                throw SeqDeckError.message((rows.count == 1 ? "" : "Segment \(index + 1): ") + "enter a whole-number \(name) position.")
            }
            return value
        }
        return LocationDraft(segments: try rows.enumerated().map { index, row in
            LocationSegmentDraft(start: try number(row.start, index, "start"), end: try number(row.end, index, "end"),
                                 reverse: row.reverse, partialStart: row.partialStart, partialEnd: row.partialEnd)
        }, kind: kind)
    }
}

/// Segment editor for local locations: rows in biological traversal order, join or
/// order, a live INSDC preview and inline validation.
struct LocationEditor: View {
    @Binding var rows: [SegmentRow]
    @Binding var kind: LocationDraft.Kind
    let length: Int
    let circular: Bool
    /// Generated text or the validation error; `unchanged` keeps the original spelling.
    let preview: (text: String?, error: String?, unchanged: Bool)
    let lastRegion: SequenceRegion?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("#"); Text("Start"); Text("End"); Text("Strand"); Text("Partial"); Text("")
                }.font(.caption).foregroundStyle(.secondary)
                ForEach($rows) { $row in
                    let index = rows.firstIndex { $0.id == row.id } ?? 0
                    GridRow {
                        Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 14, alignment: .trailing)
                        TextField("Start", text: $row.start).monospacedDigit().frame(width: 96)
                        TextField("End", text: $row.end).monospacedDigit().frame(width: 96)
                        Picker("Strand", selection: $row.reverse) {
                            Image(systemName: "arrow.right").help("Forward strand").tag(false)
                            Image(systemName: "arrow.left").help("Reverse strand (complement)").tag(true)
                        }.pickerStyle(.segmented).labelsHidden().frame(width: 84)
                        HStack(spacing: 4) {
                            Toggle("<", isOn: $row.partialStart).toggleStyle(.button)
                                .help("Partial: the feature continues beyond the start coordinate (<)")
                            Toggle(">", isOn: $row.partialEnd).toggleStyle(.button)
                                .help("Partial: the feature continues beyond the end coordinate (>)")
                        }.font(.system(.body, design: .monospaced))
                        HStack(spacing: 2) {
                            Button { move(row.id, by: -1) } label: { Image(systemName: "chevron.up") }
                                .disabled(index == 0).help("Move earlier in biological order")
                            Button { move(row.id, by: 1) } label: { Image(systemName: "chevron.down") }
                                .disabled(index == rows.count - 1).help("Move later in biological order")
                            Button { [id = row.id] in rows.removeAll { $0.id == id } } label: { Image(systemName: "minus.circle") }
                                .disabled(rows.count == 1).help("Remove segment")
                        }.buttonStyle(.borderless)
                    }
                }
            }
            HStack(spacing: 10) {
                Button { rows.append(SegmentRow(reverse: rows.last?.reverse ?? false)) } label: { Label("Add Segment", systemImage: "plus") }
                if let region = lastRegion, rows.count > 1 || rows.first.map({ $0.start != String(region.start + 1) || $0.end != String(region.endInclusive + 1) }) == true {
                    useSelection(region)
                }
                Spacer()
                if rows.count > 1 {
                    Picker("Pieces", selection: $kind) {
                        Text("join").tag(LocationDraft.Kind.join).help("One continuous molecule, e.g. exons")
                        Text("order").tag(LocationDraft.Kind.order).help("Separate pieces in a stated order")
                    }.pickerStyle(.segmented).fixedSize()
                }
            }.controlSize(.small)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: preview.error == nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(preview.error == nil ? Color.green : Color.orange)
                if let error = preview.error {
                    Text(error).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                } else if let text = preview.text {
                    Text(text).font(.system(.body, design: .monospaced)).textSelection(.enabled).lineLimit(3).truncationMode(.middle)
                    if preview.unchanged { Text("· original spelling kept").font(.caption).foregroundStyle(.secondary) }
                }
            }
            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            Text("One-based, inclusive. Rows follow biological (5′→3′) order; reverse segments read from end to start."
                 + (circular ? " A start after the end crosses the origin." : ""))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func useSelection(_ region: SequenceRegion) -> some View {
        let title = "Use Selection \(region.start + 1)–\(region.endInclusive + 1)"
        let help = "Use the most recent sequence selection for a segment"
        if rows.count == 1 {
            Button(title) { fill(0, region) }.help(help)
        } else {
            Menu(title) {
                ForEach(rows.indices, id: \.self) { index in Button("Replace Segment \(index + 1)") { fill(index, region) } }
                Divider()
                Button("Add as New Segment") { rows.append(SegmentRow(region: region, reverse: rows.last?.reverse ?? false)) }
            }.fixedSize().help(help)
        }
    }
    private func fill(_ index: Int, _ region: SequenceRegion) {
        guard rows.indices.contains(index) else { return }
        rows[index].start = String(region.start + 1); rows[index].end = String(region.endInclusive + 1)
    }
    private func move(_ id: UUID, by delta: Int) {
        guard let index = rows.firstIndex(where: { $0.id == id }), rows.indices.contains(index + delta) else { return }
        let target = index + delta
        rows.swapAt(index, target)
    }
}
