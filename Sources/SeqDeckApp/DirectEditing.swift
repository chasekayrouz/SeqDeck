import AppKit
import SwiftUI
import SeqDeckCore

/// What the sequence canvas and maps need for selection handles and feature-boundary
/// dragging. Views only report gestures; the model validates and writes via Repository.
struct DirectEditing {
    /// Edit Feature Boundaries is on and allowed for the shown record.
    var boundaries = false
    var hover: HoverState? = nil
    /// A selection end moved; the Int is the zero-based base that stays fixed.
    var onSelectionDrag: ((SequenceRegion, Int) -> Void)? = nil
    /// A feature-boundary drag ended on a new extent.
    var onResize: ((String, SequenceRegion) -> Void)? = nil
}

/// An in-progress handle or boundary drag on a canvas or map.
struct DirectDrag {
    enum Kind: Equatable { case selection, boundary(String) }
    let kind: Kind
    var drag: EndpointDrag
    let original: SequenceRegion
    /// Pointer offset from the grabbed bond at mouse-down, in points (canvas) or bases (maps).
    let grab: CGFloat
    var region: SequenceRegion { drag.region }
}

/// One-based inclusive readouts for live drags.
enum DirectReadout {
    static func span(_ region: SequenceRegion) -> String {
        "\((region.start + 1).formatted())–\((region.endInclusive + 1).formatted()) · \(region.count.formatted()) bp" + (region.ranges.count > 1 ? " · crosses origin" : "")
    }
    static func selection(_ region: SequenceRegion) -> String { "Selection " + span(region) }
    static func resize(_ feature: SequenceFeature?, drag: DirectDrag) -> String {
        let original = drag.original
        var text = "Resize “\(feature?.displayLabel ?? "feature")” · " + span(drag.region)
        if drag.region != original { text += " · was \((original.start + 1).formatted())–\((original.endInclusive + 1).formatted())" }
        if feature?.type == "CDS" { text += " · translation will be re-derived" }
        return text + " · Esc cancels"
    }
}

extension AppModel {
    /// Why Edit Feature Boundaries can't be used for the current record, or nil. Busy
    /// moments are checked when a drag starts or commits, so a save never flickers the mode.
    var boundaryEditingBlocker: String? {
        guard let record = active else { return "Open a sequence first." }
        if repository == nil { return "The repository is unavailable." }
        if record.summary.deletedAt != nil { return "Records in Trash are read-only." }
        if isScratchTab(record.id) { return "Save the scratch tab to drag feature boundaries. Edit Annotation is available in the scratch tab." }
        if comparisonVisible { return "Close the comparison to edit features." }
        if digestWorkspace { return "Return to the sequence to edit features." }
        if dnaDraft != nil { return "Save or discard the DNA draft first." }
        if annotationEditor != nil { return "Finish the annotation editor first." }
        return nil
    }
    var boundaryEditingOn: Bool { boundaryEditing && boundaryEditingBlocker == nil }
    func toggleBoundaryEditing() {
        guard boundaryEditing || (boundaryEditingBlocker == nil && canMutate) else { NSSound.beep(); return }
        boundaryEditing.toggle()
        message = boundaryEditing ? (selectedFeatureID == nil ? "Edit Feature Boundaries · select a feature, then drag its ends" : "Edit Feature Boundaries · drag the selected feature's ends") : "Feature boundaries locked"
    }
    func directEditing(for record: DNARecord) -> DirectEditing {
        // A busy repository pauses boundary drags; the toolbar badge stays steady meanwhile.
        DirectEditing(boundaries: boundaryEditingOn && canMutate && activeID == record.id, hover: hover,
                      onSelectionDrag: { [weak self] region, fixed in
                          guard let self, self.activeID == record.id else { return }
                          self.dragSelectionEnd(region, fixed: fixed)
                      },
                      onResize: { [weak self] id, region in
                          guard let self, self.activeID == record.id else { return }
                          self.resizeFeature(id, to: region)
                      })
    }
    /// A selection handle moved. The fixed end becomes the anchor, so Shift-arrows keep
    /// extending the end that was dragged.
    func dragSelectionEnd(_ region: SequenceRegion, fixed: Int) {
        guard let record = active, region.length == record.summary.length,
              let base = SequenceRegion(start: fixed, count: 1, length: region.length, circular: false) else { return }
        let value = SequenceSelection(region: region)
        guard sequenceSelection != value || inspection.coordinates.anchor != SequenceSelection(region: base) else { return }
        if inspection.coordinates.anchor != SequenceSelection(region: base) { chooseSequence(SequenceSelection(region: base)) }
        chooseSequence(value, preservingAnchor: true)
    }
    /// Commits a dragged feature boundary as one version and one undo step.
    func resizeFeature(_ id: String, to region: SequenceRegion) {
        guard boundaryEditingOn, canMutate, let repository, let record = active,
              let feature = record.features.first(where: { $0.id == id }) else { NSSound.beep(); return }
        let start = region.start + 1, end = region.endInclusive + 1
        Task {
            busy = true; defer { busy = false }
            do {
                let baseline = try await repository.annotationSnapshot(recordID: record.id)
                guard baseline.record.features == record.features, baseline.record.sha256 == record.sha256 else {
                    throw SeqDeckError.message("Annotations changed; nothing was resized. Try again.")
                }
                let resized = try AnnotationForms.resizing(feature, start: start, end: end, length: record.summary.length, topology: record.topology)
                guard resized != feature else { return }
                let features = baseline.record.features.map { $0.id == id ? resized : $0 }
                try await repository.commitAnnotations(baseline: baseline, features: features, name: "Resize \(feature.displayLabel)")
                try await annotationsChanged(recordID: record.id, selectedID: id)
                message = "Resized “\(feature.displayLabel)” to \(resized.rawLocation)" + (feature.type == "CDS" ? " · translation re-derived, previous kept as a note" : "") + " · Undo available"
            } catch { self.error = error.localizedDescription }
        }
    }
}

/// Workspace toolbar toggle for Edit Feature Boundaries; the badge keeps the mode visible.
struct BoundaryModeToggle: View {
    @ObservedObject var model: AppModel
    let record: DNARecord
    let compact: Bool
    var body: some View {
        let blocker = model.boundaryEditingBlocker
        let on = model.boundaryEditingOn
        HStack(spacing: 6) {
            Toggle(isOn: Binding(get: { on }, set: { _ in model.toggleBoundaryEditing() })) {
                Image(systemName: on ? "arrow.left.and.right.square.fill" : "arrow.left.and.right.square")
            }
            .toggleStyle(.button).controlSize(.small)
            .disabled(blocker != nil || (!on && !model.canMutate))
            .help(blocker.map { "Edit Feature Boundaries is unavailable: \($0)" } ?? "Edit Feature Boundaries (⌥⌘J): drag the selected feature's ends to resize it")
            if on && !compact {
                let (text, reason) = status
                Text(text).font(.system(size: 11, weight: .medium)).foregroundStyle(reason == nil ? Color.accentColor : .orange)
                    .lineLimit(1).padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Capsule().fill((reason == nil ? Color.accentColor : .orange).opacity(0.13)))
                    .help(reason ?? "Drag either end of the selected feature. Esc cancels; ⌘Z undoes a resize.")
            }
        }
    }
    private var status: (String, String?) {
        guard let id = model.selectedFeatureID, let feature = record.features.first(where: { $0.id == id }) else { return ("Select a feature to resize", nil) }
        if let reason = AnnotationForms.resizeBlocker(feature, length: record.summary.length, topology: record.topology) { return ("Can't resize “\(feature.displayLabel)”", reason) }
        return ("Drag “\(feature.displayLabel)” ends", nil)
    }
}
