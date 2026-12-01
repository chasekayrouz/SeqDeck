import SwiftUI
import SeqDeckCore

/// Ordered, editable list of every qualifier. Keys may repeat; a row without a value
/// is a flag such as /pseudo. Stored /translation rows are read-only (reconcile owns them).
struct QualifierListEditor: View {
    @Binding var rows: [QualifierDraft]
    static let suggestions = ["note", "gene", "product", "label", "locus_tag", "codon_start", "transl_table",
                              "ApEinfo_fwdcolor", "ApEinfo_revcolor", "standard_name", "function", "EC_number"]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if rows.isEmpty {
                Text("No qualifiers").foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach($rows) { $row in
                let index = rows.firstIndex { $0.id == row.id } ?? 0
                if Self.isDerived(row) { derivedRow(row) } else { editableRow($row, index: index) }
            }
            HStack(spacing: 10) {
                Button { rows.append(QualifierDraft(key: "note", value: "")) } label: { Label("Add Qualifier", systemImage: "plus") }
                Menu("Add") {
                    ForEach(Self.suggestions, id: \.self) { key in Button("/" + key) { rows.append(QualifierDraft(key: key, value: "")) } }
                    Divider()
                    Button("Flag (No Value)") { rows.append(QualifierDraft(key: "pseudo", value: nil)) }
                }.fixedSize()
            }.controlSize(.small)
        }
    }

    static func isDerived(_ row: QualifierDraft) -> Bool { row.original?.key == "translation" && row.key == "translation" }

    /// The first problem with a row, shown inline and re-checked on Save.
    static func problem(_ row: QualifierDraft) -> String? {
        if isDerived(row) { return nil }
        if row.key == "translation" { return "/translation is derived from the DNA; it can't be entered by hand." }
        do { _ = try row.qualifier() } catch { return error.localizedDescription }
        guard let value = row.value else { return nil }
        if row.key.hasPrefix("ApEinfo_") && row.key.hasSuffix("color") && !AnnotationForms.isDisplayColor(value) { return "Colors use #RRGGBB." }
        if row.key == "codon_start" && !["1", "2", "3"].contains(value) { return "/codon_start must be 1, 2 or 3." }
        if row.key == "transl_table" && (Int(value) ?? 0) < 1 { return "/transl_table must be a positive NCBI table number." }
        return nil
    }

    private func derivedRow(_ row: QualifierDraft) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("/translation").font(.system(.body, design: .monospaced)).foregroundStyle(.secondary).frame(width: 178, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.value ?? "").font(.system(.caption, design: .monospaced)).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                Text("Read-only · maintained from the DNA when location, type, frame or code change").font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private func editableRow(_ row: Binding<QualifierDraft>, index: Int) -> some View {
        let flag = row.wrappedValue.value == nil, id = row.wrappedValue.id
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                HStack(spacing: 2) {
                    TextField("key", text: row.key).font(.system(.body, design: .monospaced))
                    Menu {
                        ForEach(Self.suggestions, id: \.self) { key in Button(key) { row.wrappedValue.key = key } }
                    } label: { Image(systemName: "chevron.down") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Common qualifier names")
                }.frame(width: 178)
                if flag {
                    Text("Flag · no value").italic().foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    TextField("Value", text: Binding(get: { row.wrappedValue.value ?? "" }, set: { row.wrappedValue.value = $0 }), axis: .vertical)
                        .lineLimit(1...6).frame(maxWidth: .infinity)
                }
                HStack(spacing: 2) {
                    Menu {
                        Button("Move Up") { move(id, by: -1) }.disabled(index == 0)
                        Button("Move Down") { move(id, by: 1) }.disabled(index == rows.count - 1)
                        Divider()
                        Button(flag ? "Give It a Value" : "Make It a Flag (No Value)") { row.wrappedValue.value = flag ? "" : nil }
                        Button("Duplicate") {
                            if let at = rows.firstIndex(where: { $0.id == id }) { rows.insert(QualifierDraft(key: rows[at].key, value: rows[at].value), at: at + 1) }
                        }
                        Divider()
                        Button("Remove", role: .destructive) { rows.removeAll { $0.id == id } }
                    } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Reorder, flag or duplicate")
                    Button { rows.removeAll { $0.id == id } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).help("Remove /\(row.wrappedValue.key)")
                }
            }
            if let problem = Self.problem(row.wrappedValue) {
                Text(problem).font(.caption).foregroundStyle(.orange).padding(.leading, 4)
            } else if row.wrappedValue.original != nil && !row.wrappedValue.isUntouched {
                Text("Edited").font(.caption2).foregroundStyle(.secondary).padding(.leading, 4)
            }
        }
    }

    private func move(_ id: UUID, by delta: Int) {
        guard let index = rows.firstIndex(where: { $0.id == id }), rows.indices.contains(index + delta) else { return }
        let target = index + delta
        rows.swapAt(index, target)
    }
}
