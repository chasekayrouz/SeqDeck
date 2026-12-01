import AppKit
import SwiftUI
import SeqDeckCore

/// Inspector readouts for the current selection: protein properties of a selected CDS
/// (from its DNA-derived translation only) or the Tm of a short base selection. Values are
/// computed once per record version and selection, never while drawing, and never saved.
struct AnalysisSection: View {
    let model: AppModel
    let record: DNARecord
    let selection: SequenceSelection
    @State private var value = Readout.melting(.unavailable("Calculating…"))
    @State private var resolvedKey: ReadoutKey?
    @State private var showsAssumptions = false
    @State private var copied = false

    private struct ReadoutKey: Equatable {
        let record: String, version: String, checksum: String, feature: String?
        let ranges: [Range<Int>]
        let unavailable: String?
    }
    private enum Readout: Sendable {
        case protein(ProteinReadout)
        case melting(MeltingReadout)
    }
    private struct Row {
        let label: String, value: String, help: String
        /// Plain-text label for copying, where the compact label needs its full meaning.
        var copyLabel: String? = nil
    }

    private var cdsFeature: SequenceFeature? {
        guard case .feature(let id) = selection.source else { return nil }
        return record.features.first { $0.id == id && $0.type == "CDS" }
    }
    private var readoutKey: ReadoutKey {
        let feature: String? = { if case .feature(let id) = selection.source { return id }; return nil }()
        return ReadoutKey(record: record.id, version: record.versionID, checksum: record.sha256, feature: feature,
                          ranges: selection.ranges, unavailable: selection.copyUnavailable)
    }

    var body: some View {
        let key = readoutKey
        let readout = resolvedKey == key ? value : .melting(.unavailable("Calculating…"))
        let rows = Self.rows(readout)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("ANALYSIS").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                Button { showsAssumptions.toggle() } label: { Image(systemName: "info.circle") }
                    .buttonStyle(.borderless).help("How these values are calculated")
                    .popover(isPresented: $showsAssumptions, arrowEdge: .leading) { assumptions(readout) }
                Button { copy(rows) } label: { Image(systemName: copied ? "checkmark" : "doc.on.doc") }
                    .buttonStyle(.borderless).disabled(rows.isEmpty).help("Copy values")
            }
            if !rows.isEmpty {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 5) {
                    ForEach(rows, id: \.label) { row in
                        GridRow {
                            Text(row.label).font(.caption).foregroundStyle(.secondary).help(row.help)
                            Text(row.value).font(.system(size: 12).monospacedDigit()).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            let caveat: Bool = { if case .protein(.available) = readout { return true }; return false }()
            ForEach(Self.notes(readout), id: \.self) { note in
                Text(note).font(.caption).foregroundStyle(caveat ? Color.orange : .secondary)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
        .task(id: key) {
            let snapshot = record, selected = selection
            let cachedDNA = model.activeID == record.id ? model.sequenceBytes : nil
            let worker = Task.detached(priority: .userInitiated) { () throws -> Readout in
                try Task.checkCancellation()
                let dna = cachedDNA ?? Array(snapshot.bases.utf8)
                if let id = key.feature, let feature = snapshot.features.first(where: { $0.id == id && $0.type == "CDS" }),
                   let protein = try SelectionAnalysis.proteinCancellable(feature, dna: dna) { return .protein(protein) }
                return .melting(SelectionAnalysis.meltingTemperature(selected, dna: dna))
            }
            let result = try? await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
            guard !Task.isCancelled, let result else { return }
            value = result; resolvedKey = key
        }
    }

    private static func rows(_ readout: Readout) -> [Row] {
        switch readout {
        case .protein(.available(let p, _)):
            let abs = { (epsilon: Int) in String(format: "%.3f", Double(epsilon) / p.molecularWeight) }
            return [
                Row(label: "Protein", value: "\(p.length.formatted()) aa", help: "Residues before the first stop codon"),
                Row(label: "Mol. weight", value: String(format: "%.2f kDa", p.molecularWeight / 1000), help: "Average mass"),
                Row(label: "pI", value: String(format: "%.2f", p.isoelectricPoint), help: "Isoelectric point"),
                Row(label: "ε₂₈₀ reduced", value: "\(p.extinctionReduced.formatted()) M⁻¹cm⁻¹", help: "Molar extinction coefficient, all Cys reduced",
                    copyLabel: "ε280, all Cys reduced"),
                Row(label: "ε₂₈₀ cystines", value: "\(p.extinctionCystines.formatted()) M⁻¹cm⁻¹", help: "Molar extinction coefficient, all Cys pairs as cystines",
                    copyLabel: "ε280, all Cys as cystines"),
                Row(label: "Abs 0.1%", value: "\(abs(p.extinctionReduced)) · \(abs(p.extinctionCystines))",
                    help: "Absorbance at 280 nm of 1 g/L, 1 cm (all Cys reduced · as cystines)", copyLabel: "Abs 0.1% (reduced · cystines)")
            ]
        case .melting(.celsius(let tm, _)):
            return [Row(label: "Tm", value: String(format: "%.1f °C", tm), help: "Duplex melting temperature: " + MeltingTemperature.assumptions)]
        default: return []
        }
    }
    private static func notes(_ readout: Readout) -> [String] {
        switch readout {
        case .protein(.available(_, let caveats)): return caveats
        case .protein(.unavailable(let reason)): return [reason]
        case .melting(.celsius(_, let palindrome)):
            return palindrome ? ["Self-complementary: symmetry correction applied."] : []
        case .melting(.unavailable(let reason)): return reason.isEmpty ? [] : [reason]
        }
    }

    @ViewBuilder private func assumptions(_ readout: Readout) -> some View {
        let protein: Bool = { if case .protein = readout { return true }; return false }()
        VStack(alignment: .leading, spacing: 8) {
            Text(protein ? "Protein properties" : "Melting temperature").font(.headline)
            Text(protein ? Self.proteinAssumptions : Self.meltingAssumptions)
                .font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            Text("Help ▸ SeqDeck Conventions ▸ Calculations has the formulas.").font(.caption).foregroundStyle(.secondary)
        }.padding(14).frame(width: 320)
    }
    static let proteinAssumptions = "Calculated from the DNA-derived translation; a stored /translation is never used. "
        + ProteinProperties.assumptions + " Abs 0.1% is ε₂₈₀ divided by the molecular weight (1 g/L, 1 cm path)."
    static let meltingAssumptions = MeltingTemperature.assumptions
        + " SantaLucia (1998) unified parameters with entropy salt correction. Self-complementary sequences use the symmetry correction and Cₜ rather than Cₜ/4."

    private func copy(_ rows: [Row]) {
        var lines = rows.map { "\($0.copyLabel ?? $0.label)\t\($0.value)" }
        if let feature = cdsFeature { lines.insert("CDS\t\(feature.displayLabel)", at: 0) }
        else { lines.insert("Selection\t" + selection.ranges.map { "\($0.lowerBound + 1)–\($0.upperBound)" }.joined(separator: ", "), at: 0) }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        copied = true
        Task { try? await Task.sleep(for: .seconds(1.2)); copied = false }
    }
}
