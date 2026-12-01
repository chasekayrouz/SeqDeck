import AppKit
import SwiftUI
import SeqDeckCore

/// Canvas, map and menu gestures. Every write still goes through the annotation
/// workflow and Repository; these helpers only select, copy, hide and navigate.
extension AppModel {
    func perform(_ action: CanvasAction) {
        guard let record = active else { return }
        switch action {
        case .editFeature(let id): chooseFeature(id); editAnnotation()
        case .deleteFeature(let id): chooseFeature(id); deleteSelectedAnnotation()
        case .hideFeature(let id): setHidden([id], hidden: true); if selectedFeatureID == id { selectedFeatureID = nil }
        case .hideType(let type):
            var types = ViewSetting.types(UserDefaults.standard.string(forKey: ViewSetting.hiddenTypes) ?? ViewSetting.defaultHiddenTypes)
            types.insert(type); UserDefaults.standard.set(ViewSetting.csv(types), forKey: ViewSetting.hiddenTypes)
        case .copySelection(let reverse): copySequence(reverse: reverse, explicit: true)
        case .copyFeature(let id, let reverse): chooseFeature(id); copySequence(reverse: reverse, explicit: true)
        case .copyTranslation(let id):
            guard let feature = record.features.first(where: { $0.id == id }), let protein = Translation.evaluate(feature, bases: record.bases)?.derived else { return }
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(protein, forType: .string)
            message = "Copied \(protein.count)-residue translation of \(feature.displayLabel)"
        case .annotateSelection: editAnnotation(create: true)
        case .findEnzymesInSelection:
            digestRegionFilter = .inside; digestsVisible = true
        case .useSelectionForFind: useSelectionForFind()
        case .extendSelection(let delta): extendSelection(by: delta)
        case .extendSelectionToEnd(let end): extendSelection(toEnd: end)
        case .showSiteInDigests(let site): selectedSite = site; digestsVisible = true; selectedEnzymes.insert(site.enzyme.name)
        case .zoom(let value): setZoom(value)
        case .zoomToSelection: zoomToSelection()
        case .annotateFromLibrary: annotateFromLibrary()
        case .analysis(let action): performAnalysis(action)
        case .copyAs(let format): copySelection(as: format)
        case .exportSelection: promptSelectionExport()
        case .image(let action): performImageExport(action)
        case .featurePaste(let action): performFeaturePaste(action)
        case .dnaOperation(let action): performDNAOperation(action)
        }
    }

    // MARK: Hidden features
    func hiddenFeatureIDs(for record: DNARecord, hiddenTypes: Set<String>, showFeatures: Bool) -> Set<String> {
        if !showFeatures { return Set(record.features.map(\.id)) }
        let state = inspectionStates[record.id]
        var hidden = state?.hiddenFeatures ?? []
        if !hiddenTypes.isEmpty { for feature in record.features where hiddenTypes.contains(feature.type) { hidden.insert(feature.id) } }
        return hidden.subtracting(state?.shownFeatures ?? [])
    }
    func showAllFeatures() {
        updateInspection { $0.hiddenFeatures = []; $0.shownFeatures = [] }
        UserDefaults.standard.set("", forKey: ViewSetting.hiddenTypes)
        UserDefaults.standard.set(true, forKey: ViewSetting.showFeatures)
    }
    /// Flips a feature's effective visibility, overriding a hidden type when needed.
    func setHidden(_ ids: Set<String>, hidden: Bool) {
        updateInspection { state in
            if hidden { state.hiddenFeatures.formUnion(ids); state.shownFeatures.subtract(ids) }
            else { state.hiddenFeatures.subtract(ids); state.shownFeatures.formUnion(ids) }
        }
    }
    func toggleHidden(_ id: String, currentlyHidden: Bool) { setHidden([id], hidden: !currentlyHidden) }

    // MARK: Keyboard selection
    /// Moves the free end of the selection; the anchor (where selection began) stays.
    /// Uses a signed extent from the anchor, so on a circle a selection keeps growing in
    /// the pressed direction instead of flipping to the shorter arc halfway round.
    func extendSelection(by delta: Int) {
        guard let record = active, let region = sequenceSelection?.region else { return }
        let n = record.summary.length, circular = record.topology == .circular
        let anchor = inspection.coordinates.anchor?.ranges.first?.lowerBound ?? region.start
        let extent = anchor == region.start ? region.count - 1 : -(region.count - 1)
        let next = circular ? max(-(n - 1), min(n - 1, extent + delta)) : max(-anchor, min(n - 1 - anchor, extent + delta))
        let start = next >= 0 ? anchor : ((anchor + next) % n + n) % n
        guard let moved = SequenceRegion(start: start, count: abs(next) + 1, length: n, circular: circular) else { return }
        chooseSequence(SequenceSelection(region: moved), reveal: true, preservingAnchor: true)
    }
    func extendSelection(toEnd end: Bool) {
        guard let record = active, sequenceSelection != nil else { return }
        chooseBase(end ? record.summary.length - 1 : 0, extending: true)
        updateInspection { $0.navigationToken += 1 }
    }

    // MARK: Zoom
    var sequenceZoom: Double { UserDefaults.standard.object(forKey: ViewSetting.zoom) as? Double ?? 1 }
    func setZoom(_ value: Double) {
        let clamped = min(max(value, ViewSetting.zoomRange.lowerBound), ViewSetting.zoomRange.upperBound)
        UserDefaults.standard.set((clamped * 100).rounded() / 100, forKey: ViewSetting.zoom)
    }
    func zoom(in zoomIn: Bool) {
        if activeViewMode == .linear {
            updateInspection { $0.linearZoom = min(maximumLinearZoom, max(1, $0.linearZoom * (zoomIn ? 1.6 : 1 / 1.6))) }
            updateInspection { $0.navigationToken += 1 }
        } else { setZoom(sequenceZoom * (zoomIn ? 1.15 : 1 / 1.15)) }
    }
    func resetZoom() {
        if activeViewMode == .linear { updateInspection { $0.linearZoom = 1 } } else { setZoom(1) }
    }
    /// About 14 points per base at most on a 1,000-point map.
    var maximumLinearZoom: Double { max(1, Double(active?.summary.length ?? 1) / 70) }
    func zoomToSelection() {
        guard let record = active, let selection = sequenceSelection, selection.count > 0 else { return }
        if activeViewMode == .plasmid { activeViewMode = .linear }
        if activeViewMode == .linear {
            let span = selection.region.map { $0.count } ?? selection.count
            updateInspection { $0.linearZoom = min(maximumLinearZoom, max(1, Double(record.summary.length) / Double(max(1, span)) * 0.8)); $0.navigationToken += 1 }
        } else { updateInspection { $0.navigationToken += 1 } }
    }

    // MARK: Find and Go To
    func useSelectionForFind() {
        guard let selection = sequenceSelection, let bases = selection.copiedBases(sequenceBytes) else { NSSound.beep(); return }
        guard bases.count <= 2000 else { message = "Selections over 2,000 bp are too long to search for"; NSSound.beep(); return }
        updateInspection { $0.motif.visible = true; $0.motif.mode = .dna }
        setMotifQuery(bases, force: true)
        motifFocusRequest += 1
    }
    /// One-based inclusive input: "1234", "100-250", "100..250", "100+50" or "900-20" (wraps on circles).
    func goTo(_ text: String) throws {
        guard let record = active else { return }
        let n = record.summary.length, circular = record.topology == .circular
        let cleaned = text.replacingOccurrences(of: ",", with: "").replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "..", with: "-").replacingOccurrences(of: "–", with: "-")
        func number(_ s: Substring) throws -> Int {
            guard let value = Int(s), value >= 1, value <= n else { throw SeqDeckError.message("Positions must be between 1 and \(n.formatted()).") }
            return value
        }
        let region: SequenceRegion?
        if let plus = cleaned.firstIndex(of: "+") {
            let start = try number(cleaned[..<plus]); guard let count = Int(cleaned[cleaned.index(after: plus)...]), count > 0 else { throw SeqDeckError.message("Enter a length after +.") }
            guard count <= n else { throw SeqDeckError.message("The length exceeds the sequence.") }
            region = SequenceRegion(start: start - 1, count: count, length: n, circular: circular)
            guard region != nil else { throw SeqDeckError.message("That range runs past the end of this linear sequence.") }
        } else if let dash = cleaned.firstIndex(of: "-"), dash != cleaned.startIndex {
            let start = try number(cleaned[..<dash]), end = try number(cleaned[cleaned.index(after: dash)...])
            if start <= end { region = SequenceRegion(start: start - 1, count: end - start + 1, length: n, circular: false) }
            else {
                guard circular else { throw SeqDeckError.message("Start is after end. Only circular sequences can wrap across the origin.") }
                region = SequenceRegion(start: start - 1, count: n - start + 1 + end, length: n, circular: true)
            }
        } else {
            let base = try number(Substring(cleaned))
            chooseBase(base - 1, extending: false)
            updateInspection { $0.navigationToken += 1 }
            return
        }
        guard let region else { throw SeqDeckError.message("That range is not valid for this sequence.") }
        chooseSequence(SequenceSelection(region: region), reveal: true)
    }
}

/// ⌘L: jump to a position or select an exact one-based range.
struct GoToSheet: View {
    @ObservedObject var model: AppModel
    @State private var text = ""
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Go To / Select Range").font(.headline)
            TextField("1234 · 100-250 · 100+50", text: $text).textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced))
                .onSubmit(go)
            Text(model.active?.topology == .circular ? "One-based, inclusive. A start after the end crosses the origin." : "One-based, inclusive.")
                .font(.caption).foregroundStyle(.secondary)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack { Spacer(); Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction); Button("Go", action: go).keyboardShortcut(.defaultAction) }
        }.padding(18).frame(width: 360)
    }
    private func go() {
        do { try model.goTo(text); dismiss() } catch { self.error = error.localizedDescription }
    }
}
