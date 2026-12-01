import SwiftUI
import SeqDeckCore

/// Multi-feature operations on the feature table selection. Each is ONE
/// `commitAnnotations` call: one version and one undo step with a clear title.
extension AppModel {
    static func featureCount(_ count: Int) -> String { count == 1 ? "Feature" : "\(count) Features" }

    func deleteFeatures(_ ids: Set<String>, recordID: String) {
        let kept = selectedFeatureID.flatMap { ids.contains($0) ? nil : $0 }
        bulkFeatureChange("Delete \(Self.featureCount(ids.count))", recordID: recordID, selecting: kept) { try AnnotationBulk.deleting(ids, from: $0) }
    }
    /// nil restores the default color.
    func recolorFeatures(_ ids: Set<String>, recordID: String, hex: String?) {
        bulkFeatureChange("Recolor \(Self.featureCount(ids.count))", recordID: recordID, selecting: selectedFeatureID) { try AnnotationBulk.recoloring(ids, color: hex, in: $0) }
    }
    func changeFeatureType(_ ids: Set<String>, recordID: String, to type: String) async throws {
        let name = ids.count == 1 ? "Change Feature Type" : "Change Type of \(ids.count) Features"
        try await commitFeatureList(recordID: recordID, name: name, selecting: selectedFeatureID) { try AnnotationBulk.retyping(ids, to: type, in: $0) }
    }

    private func bulkFeatureChange(_ name: String, recordID: String, selecting: String?, _ transform: @escaping @Sendable ([SequenceFeature]) throws -> [SequenceFeature]) {
        Task {
            do { try await commitFeatureList(recordID: recordID, name: name, selecting: selecting, transform) }
            catch { self.error = error.localizedDescription }
        }
    }
    /// Commits a transformed copy of the record's current features, refusing if the
    /// repository no longer matches what this tab shows. Failures change nothing.
    func commitFeatureList(recordID: String, name: String, selecting: String?, _ transform: @escaping @Sendable ([SequenceFeature]) throws -> [SequenceFeature]) async throws {
        guard canMutate, let repository else { throw SeqDeckError.message("Repository is busy.") }
        guard !isScratchTab(recordID), dnaDraft?.recordID != recordID else {
            throw SeqDeckError.message("Save or discard the draft, or save the scratch tab, before editing its features.")
        }
        guard let shown = tabs.first(where: { $0.id == recordID }), shown.summary.deletedAt == nil else { throw SeqDeckError.message("Open the record to edit its features.") }
        busy = true; defer { busy = false }
        let baseline = try await repository.annotationSnapshot(recordID: recordID)
        guard baseline.record.features == shown.features else { throw SeqDeckError.message("Annotations changed; reopen the record before editing.") }
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try transform(baseline.record.features)
        }
        let features = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
        try Task.checkCancellation()
        try await repository.commitAnnotations(baseline: baseline, features: features, name: name)
        try await annotationsChanged(recordID: recordID, selectedID: selecting.flatMap { id in features.contains { $0.id == id } ? id : nil })
        message = "\(name) · Undo available"
    }
}

/// Context-menu and header items for a feature table selection.
struct FeatureBulkMenu: View {
    @ObservedObject var model: AppModel
    let record: DNARecord
    let ids: Set<String>
    @Binding var request: FeatureBulkRequest?
    private var disabled: Bool {
        ids.isEmpty || !model.canMutate || record.summary.deletedAt != nil
            || model.isScratchTab(record.id) || model.dnaDraft?.recordID == record.id
    }
    var body: some View {
        if ids.count > 1 {
            Button("Delete \(ids.count) Features") { model.deleteFeatures(ids, recordID: record.id) }.disabled(disabled)
        }
        Menu(ids.count > 1 ? "Recolor \(ids.count) Features" : "Recolor") {
            ForEach(FeatureColors.palette, id: \.hex) { entry in
                Button { model.recolorFeatures(ids, recordID: record.id, hex: entry.hex) } label: {
                    Label { Text(entry.name) } icon: { Image(nsImage: FeatureColors.swatchImage(entry.hex)) }
                }
            }
            Divider()
            Button("Custom…") { request = FeatureBulkRequest(ids: ids, kind: .recolor) }
            Button("Default") { model.recolorFeatures(ids, recordID: record.id, hex: nil) }
        }.disabled(disabled)
        Button(ids.count > 1 ? "Change Type of \(ids.count) Features…" : "Change Type…") { request = FeatureBulkRequest(ids: ids, kind: .retype) }.disabled(disabled)
    }
}

struct FeatureBulkRequest: Identifiable {
    enum Kind { case recolor, retype }
    let id = UUID()
    let ids: Set<String>
    let kind: Kind
}

/// Custom recolor or Change Type for several features; errors stay in the sheet and
/// nothing is saved.
struct FeatureBulkSheet: View {
    @ObservedObject var model: AppModel
    let record: DNARecord
    let request: FeatureBulkRequest
    @State private var hex: String?
    @State private var type = ""
    @State private var error: String?
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss
    private static let commonTypes = ["CDS", "gene", "promoter", "terminator", "rep_origin", "primer_bind", "protein_bind", "RBS",
                                      "enhancer", "polyA_signal", "sig_peptide", "LTR", "misc_feature"]
    private var features: [SequenceFeature] { record.features.filter { request.ids.contains($0.id) } }
    private var count: String { request.ids.count == 1 ? "1 feature" : "\(request.ids.count) features" }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(request.kind == .recolor ? "Recolor \(count)" : "Change Type of \(count)").font(.title3.weight(.semibold))
            Text(features.prefix(4).map(\.displayLabel).joined(separator: ", ") + (features.count > 4 ? ", …" : ""))
                .foregroundStyle(.secondary).lineLimit(2)
            if request.kind == .recolor {
                ColorSwatchPicker(hex: $hex, defaultColor: FeatureTypeColors.color(for: features.first?.type ?? ""), defaultTitle: "Default")
                Text("Sets /ApEinfo_fwdcolor (and an existing /ApEinfo_revcolor). Default removes both.").font(.caption).foregroundStyle(.secondary)
            } else {
                HStack {
                    TextField("Feature type", text: $type).textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced)).frame(width: 220).onSubmit(apply)
                    Menu("Common Types") { ForEach(Self.commonTypes, id: \.self) { value in Button(value) { type = value } } }.fixedSize()
                }
                Text("CDS translations are superseded into notes when the type changes. Translation-exception CDSs keep their type, and then nothing is changed.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let error { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply", action: apply).keyboardShortcut(.defaultAction)
                    .disabled(saving || (request.kind == .retype && type.trimmingCharacters(in: .whitespaces).isEmpty))
            }
        }
        .padding(20).frame(width: 560)
        .onAppear {
            let types = Set(features.map(\.type))
            type = types.count == 1 ? types.first! : ""
            let colors = Set(features.map { $0.values("ApEinfo_fwdcolor").first?.uppercased() })
            hex = colors.count == 1 ? colors.first! : FeatureColors.palette[0].hex
        }
    }
    private func apply() {
        guard !saving else { return }
        if request.kind == .recolor { model.recolorFeatures(request.ids, recordID: record.id, hex: hex); dismiss(); return }
        saving = true; error = nil
        Task {
            do { try await model.changeFeatureType(request.ids, recordID: record.id, to: type); dismiss() }
            catch { self.error = error.localizedDescription; saving = false }
        }
    }
}
