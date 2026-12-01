import AppKit
import SwiftUI
import SeqDeckCore

enum FindMode: String, CaseIterable, Identifiable { case dna = "DNA", protein = "Protein"; var id: String { rawValue } }

struct MotifState {
    var visible = false
    var query = ""
    var results: MotifResults?
    var current: Int?
    var message = "Exact DNA · both strands"
    var generation = UUID()
    var running = false
    var mode = FindMode.dna
    var options = PatternOptions()
    /// Reference ranges captured when "Within selection" was turned on.
    var withinSelection: [Range<Int>]?
    /// The user's selection that the first hit replaced, used for "Within selection".
    var replacedSelection: [Range<Int>]?
    /// Feature IDs when the query is a name rather than DNA.
    var featureMatches: [String] = []
    /// A zero-based base when the query is a number.
    var position: Int?
    var listVisible = false
    var summary: String {
        if mode == .protein { return "Protein · CDS translations and six frames" + (withinSelection != nil ? " · in selection" : "") }
        var parts = [options.iupac ? "IUPAC" : "Exact DNA"]
        if options.mismatches > 0 { parts.append("≤\(options.mismatches) \(options.indels ? "edit" : "mismatch")\(options.mismatches == 1 ? "" : (options.indels ? "s" : "es"))") }
        parts.append(options.strands == .both ? "both strands" : options.strands == .forward ? "forward strand" : "reverse strand")
        if withinSelection != nil { parts.append("in selection") }
        return parts.joined(separator: " · ")
    }
}

extension AppModel {
    /// Synchronize coordinates only between windows displaying this immutable version.
    private func selectionPeers(for record: DNARecord) -> [AppModel] {
        guard !isScratchTab(record.id), !library.restoring else { return [] }
        return library.workspaces.filter { peer in
            peer !== self && peer.activeID == record.id && peer.active?.versionID == record.versionID
        }
    }

    func adoptDisplayedSelection() {
        guard let record = active, let peer = selectionPeers(for: record).first else { return }
        receiveSelection(peer.inspection.coordinates, for: record.id)
    }

    func storeInspection(_ state: RecordInspectionState, for id: String, shareSelection: Bool = true) {
        let changed = (inspectionStates[id]?.coordinates ?? SequenceSelectionState()) != state.coordinates
        inspectionStates[id] = state
        guard changed, shareSelection, activeID == id, let record = active else { return }
        for peer in selectionPeers(for: record) { peer.receiveSelection(state.coordinates, for: id) }
    }

    private func receiveSelection(_ coordinates: SequenceSelectionState, for id: String) {
        var state = inspectionStates[id] ?? RecordInspectionState()
        guard state.coordinates != coordinates else { return }
        state.coordinates = coordinates
        state.selectedFragment = nil
        state.motif.current = nil
        if let selection = coordinates.selected, let region = selection.region {
            if case .feature = selection.source {} else { state.lastRegion = region }
        }
        inspectionStates[id] = state
    }

    var sequenceSelection: SequenceSelection? { inspection.coordinates.selected }
    var motifState: MotifState { inspection.motif }
    var navigationToken: Int { inspection.navigationToken }
    var motifCoverage: [Range<Int>] { motifState.visible ? motifState.results?.coverage ?? [] : [] }
    var motifForward: [Range<Int>] { motifState.visible ? motifState.results?.forwardCoverage ?? [] : [] }
    var motifReverse: [Range<Int>] { motifState.visible ? motifState.results?.reverseCoverage ?? [] : [] }
    var annotationRegion: SequenceRegion? { sequenceSelection?.copyUnavailable == nil ? sequenceSelection?.region : nil }
    var sequenceBytes: [UInt8] {
        guard let record = active else { return [] }
        if let cached = nucleotideCache[record.id], cached.0 == record.sha256 { return cached.1 }
        let bytes = Array(record.bases.utf8); nucleotideCache[record.id] = (record.sha256, bytes); gcPrefixes[record.id] = nil; return bytes
    }
    var selectionGC: Double? {
        guard let id = activeID, let selection = sequenceSelection, selection.count > 0 else { return nil }
        let bytes = sequenceBytes
        if gcPrefixes[id] == nil {
            var prefix = [Int](); prefix.reserveCapacity(bytes.count + 1); prefix.append(0)
            for byte in bytes { prefix.append(prefix.last! + (byte == 67 || byte == 71 ? 1 : 0)) }
            gcPrefixes[id] = prefix
        }
        guard let prefix = gcPrefixes[id] else { return nil }
        let gc = selection.ranges.reduce(0) { $0 + prefix[$1.upperBound] - prefix[$1.lowerBound] }
        return 100 * Double(gc) / Double(selection.count)
    }
    func chooseSequence(_ value: SequenceSelection, extending: Bool = false, shortest: Bool = false, reveal: Bool = false, preservingAnchor: Bool = false) {
        guard let record = active else { return }
        if motifState.running {
            motifTasks[record.id]?.cancel(); motifTasks[record.id] = nil
            updateInspection { $0.motif.generation = UUID(); $0.motif.running = false; $0.motif.message = "Search interrupted by selection" }
        }
        updateInspection {
            if preservingAnchor { $0.coordinates.updateDrag(value, length: record.summary.length) }
            else { $0.coordinates.select(value, extending: extending, circularShortest: shortest && record.topology == .circular, length: record.summary.length) }
            if let selected = $0.coordinates.selected, let region = selected.region {
                if case .feature = selected.source {} else { $0.lastRegion = region }
            }
            $0.motif.current = nil; $0.selectedFragment = nil
            if reveal { $0.navigationToken += 1 }
        }
    }
    func chooseBase(_ base: Int, extending: Bool, shortest: Bool = false) {
        guard let record = active, let region = SequenceRegion(start: base, count: 1, length: record.summary.length, circular: false) else { return }
        chooseSequence(SequenceSelection(region: region), extending: extending, shortest: shortest)
    }
    func chooseFeature(_ id: String, extending: Bool = false, shortest: Bool = false, reveal: Bool = false) {
        guard let record = active, let feature = record.features.first(where: { $0.id == id }) else { return }
        chooseSequence(SequenceSelection(feature: feature, length: record.summary.length, circular: record.topology == .circular), extending: extending, shortest: shortest, reveal: reveal)
        inspectorVisible = true
    }
    /// Clicking a translated residue selects its codon (biological order, possibly split by a join).
    func chooseCodon(featureID: String, positions: [Int]) {
        guard let record = active, let feature = record.features.first(where: { $0.id == featureID }), let first = positions.first else { return }
        let reverse = feature.location.segments.first { $0.range.contains(first) }?.strand == .reverse
        guard let codon = SequenceSelection(codon: positions, reverse: reverse, length: record.summary.length, circular: record.topology == .circular) else { return }
        chooseSequence(codon)
    }
    func focusMotifSearch() {
        guard active != nil, annotationEditor == nil, NSApp.modalWindow == nil,
              !(NSApp.keyWindow is NSPanel), NSApp.keyWindow?.sheetParent == nil, NSApp.keyWindow?.attachedSheet == nil else { return }
        comparisonVisible = false; digestWorkspace = false
        updateInspection { $0.motif.visible = true }
        motifFocusRequest += 1
        if !motifState.query.isEmpty { setMotifQuery(motifState.query) }
    }
    func dismissMotifSearch() {
        if let id = activeID { motifTasks[id]?.cancel(); motifTasks[id] = nil }
        updateInspection { $0.motif.visible = false; $0.motif.generation = UUID(); $0.motif.running = false }
        sequenceFocusRequest += 1
    }
    func updateFind(_ change: (inout MotifState) -> Void) {
        updateInspection { change(&$0.motif) }
        setMotifQuery(motifState.query, force: true)
    }
    func setMotifQuery(_ raw: String, force: Bool = false) {
        guard let record = active else { return }
        if !force && raw == motifState.query && (motifState.results != nil || motifState.running || !motifState.featureMatches.isEmpty || motifState.position != nil) { return }
        let id = record.id, checksum = record.sha256, generation = UUID()
        let origin = sequenceSelection?.ranges.first?.lowerBound ?? 0
        motifTasks[id]?.cancel()
        updateInspection {
            $0.motif.query = raw; $0.motif.results = nil; $0.motif.current = nil; $0.motif.featureMatches = []; $0.motif.position = nil
            $0.motif.generation = generation; $0.motif.running = false
            if $0.coordinates.selected?.source == .motif { $0.coordinates.clear() }
        }
        // A pasted FASTA record searches its sequence, not its header line.
        var query = raw
        if query.hasPrefix(">") { query = query.firstIndex(of: "\n").map { String(query[query.index(after: $0)...]) } ?? "" }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let state = motifState, n = record.summary.length, circular = record.topology == .circular
        guard !trimmed.isEmpty else { updateInspection { $0.motif.message = state.summary }; return }
        if state.mode == .dna, trimmed.allSatisfy({ $0.isNumber || $0 == "," }) {
            let value = Int(trimmed.filter(\.isNumber)) ?? 0
            updateInspection {
                if value >= 1 && value <= n { $0.motif.position = value - 1; $0.motif.message = "Return goes to base \(value.formatted())" }
                else { $0.motif.message = "Positions run from 1 to \(n.formatted())" }
            }
            return
        }
        let bytes = sequenceBytes, features = record.features, scope = state.withinSelection
        func finish(palindrome: Bool, _ search: @escaping @Sendable () throws -> MotifResults) {
            updateInspection { $0.motif.running = true; $0.motif.message = "Searching…" }
            motifTasks[id] = Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    var result = try search()
                    if let scope {
                        // Within-selection keeps only hits whose bases all lie inside the captured ranges.
                        let kept = result.hits.filter { hit in hit.pieces.allSatisfy { piece in scope.contains { $0.lowerBound <= piece.lowerBound && $0.upperBound >= piece.upperBound } } }
                        result = MotifResults.build(hits: kept, palindrome: palindrome)
                    }
                    try Task.checkCancellation()
                    await self?.receiveMotif(result, id: id, checksum: checksum, generation: generation, origin: origin)
                } catch is CancellationError {
                } catch {
                    let message = error.localizedDescription
                    await self?.finishMotifError(message, id: id, generation: generation)
                }
            }
        }
        if state.mode == .protein {
            do {
                let peptide = try ProteinSearch.normalize(trimmed)
                let strands = state.options.strands
                finish(palindrome: false) { try ProteinSearch.find(peptide, dna: bytes, circular: circular, features: features, strands: strands) }
            } catch { updateInspection { $0.motif.message = error.localizedDescription } }
            return
        }
        do {
            let pattern = try DNAAlphabet.normalizeMotif(trimmed)
            let options = state.options
            let slack = options.indels ? options.mismatches : 0
            guard pattern.count <= n + slack else { updateInspection { $0.motif.message = "Motif is longer than this sequence" }; return }
            finish(palindrome: DNAAlphabet.reverseComplement(pattern) == pattern) { try PatternSearch.find(pattern, in: bytes, circular: circular, options: options) }
        } catch {
            // Not DNA: treat it as a feature name.
            let needle = trimmed.lowercased()
            let named = features.filter { feature in
                ([feature.displayLabel, feature.label] + feature.values("gene") + feature.values("product")).contains { $0.lowercased().contains(needle) }
            }.map(\.id)
            updateInspection {
                $0.motif.featureMatches = named
                $0.motif.message = named.isEmpty ? "No DNA or feature name matches · use ACGT/IUPAC letters" : "\(named.count) feature\(named.count == 1 ? "" : "s") named “\(trimmed)” · Return selects"
            }
        }
    }
    private func finishMotifError(_ message: String, id: String, generation: UUID) {
        guard var state = inspectionStates[id], state.motif.generation == generation else { return }
        state.motif.running = false; state.motif.message = message
        storeInspection(state, for: id); motifTasks[id] = nil
    }
    private func receiveMotif(_ result: MotifResults, id: String, checksum: String, generation: UUID, origin: Int) {
        guard tabs.contains(where: { $0.id == id && $0.sha256 == checksum }),
              var state = inspectionStates[id], state.motif.generation == generation else { return }
        state.motif.results = result; state.motif.running = false
        state.motif.message = result.hits.isEmpty ? "No matches · \(state.motif.summary)" : state.motif.summary
        if !result.hits.isEmpty, let length = tabs.first(where: { $0.id == id })?.summary.length {
            if let current = state.coordinates.selected, current.source != .motif { state.motif.replacedSelection = current.ranges }
            let index = result.hits.firstIndex { $0.region.start >= origin } ?? 0
            state.motif.current = index
            if let selection = Self.selection(for: result.hits[index], length: length) { state.coordinates.select(selection, length: length) }
            state.selectedFragment = nil; state.navigationToken += 1
        }
        storeInspection(state, for: id); motifTasks[id] = nil
    }
    static func selection(for hit: MotifHit, length: Int) -> SequenceSelection? {
        if let positions = hit.positions { return SequenceSelection(positions: positions, reverse: hit.reverse, length: length, circular: true, source: .motif) }
        return SequenceSelection(region: hit.region, source: .motif)
    }
    func cycleMotif(_ direction: Int) {
        let state = motifState
        if let position = state.position, direction != 0 {
            chooseBase(position, extending: false); updateInspection { $0.navigationToken += 1 }; return
        }
        if !state.featureMatches.isEmpty {
            let currentIndex = state.featureMatches.firstIndex { $0 == selectedFeatureID }
            guard let index = MotifResults.cycle(currentIndex, by: direction, count: state.featureMatches.count) else { return }
            chooseFeature(state.featureMatches[index], reveal: true); return
        }
        guard let results = state.results, let index = MotifResults.cycle(state.current, by: direction, count: results.hits.count) else { return }
        selectMotifHit(index)
    }
    func selectMotifHit(_ index: Int) {
        guard let record = active, let results = motifState.results, results.hits.indices.contains(index),
              let selection = Self.selection(for: results.hits[index], length: record.summary.length) else { return }
        updateInspection {
            $0.motif.current = index
            $0.coordinates.select(selection, length: record.summary.length)
            $0.selectedFragment = nil; $0.navigationToken += 1
        }
    }
    func toggleFindWithinSelection() {
        if motifState.withinSelection != nil { updateFind { $0.withinSelection = nil }; return }
        let ranges = (sequenceSelection?.source == .motif ? motifState.replacedSelection : sequenceSelection?.ranges) ?? []
        guard !ranges.isEmpty else { NSSound.beep(); return }
        updateFind { $0.withinSelection = ranges }
    }
    /// `explicit` is a menu action naming its target; keyboard ⌘C still defers to text fields.
    func copySequence(reverse: Bool = false, explicit: Bool = false) {
        // Native text editors and selectable inspector text retain ownership of Cmd+C.
        guard explicit || !(NSApp.keyWindow?.firstResponder is NSTextView), NSApp.modalWindow == nil,
              NSApp.keyWindow?.attachedSheet == nil, !comparisonVisible, !digestWorkspace else { return }
        guard let value = sequenceSelection?.copiedBases(sequenceBytes, reverse: reverse) else {
            if let reason = sequenceSelection?.copyUnavailable { message = reason; NSSound.beep() }; return
        }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string)
    }
}

struct MotifSearchBar: View {
    @ObservedObject var model: AppModel
    var body: some View {
        let state = model.motifState
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                MotifTextField(text: state.query, placeholder: state.mode == .dna ? "DNA, feature name or position" : "Peptide (one-letter, X = any)",
                    focusRequest: model.motifFocusRequest,
                    onChange: { model.setMotifQuery($0) }, onNavigate: { model.cycleMotif($0) }, onClose: { model.dismissMotifSearch() })
                if let results = state.results, !results.hits.isEmpty {
                    Text(state.current.map { index in
                        let hit = results.hits[index]
                        return "\(index + 1) of \(results.hits.count) · \(hit.reverse ? "−" : "+")" + (hit.edits > 0 ? " · \(hit.edits) edit\(hit.edits == 1 ? "" : "s")" : "") + (hit.label.map { " · \($0)" } ?? "")
                    } ?? "\(results.hits.count) matches")
                        .font(.system(size: 11, design: .monospaced)).lineLimit(1).fixedSize()
                } else { Text(state.message).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail) }
                Picker("Mode", selection: Binding(get: { state.mode }, set: { mode in model.updateFind { $0.mode = mode } })) {
                    ForEach(FindMode.allCases) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.small)
                Menu {
                    Toggle("IUPAC codes match their bases", isOn: Binding(get: { state.options.iupac }, set: { value in model.updateFind { $0.options.iupac = value } }))
                        .disabled(state.mode == .protein)
                    Picker("Mismatches", selection: Binding(get: { state.options.mismatches }, set: { value in model.updateFind { $0.options.mismatches = value } })) {
                        Text("Exact").tag(0); ForEach(1...PatternSearch.maximumMismatches, id: \.self) { Text("Up to \($0)").tag($0) }
                    }.disabled(state.mode == .protein)
                    Toggle("Allow insertions and deletions", isOn: Binding(get: { state.options.indels }, set: { value in model.updateFind { $0.options.indels = value } }))
                        .disabled(state.mode == .protein || state.options.mismatches == 0)
                    Picker("Strands", selection: Binding(get: { state.options.strands }, set: { value in model.updateFind { $0.options.strands = value } })) {
                        ForEach(StrandScope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Toggle("Within current selection", isOn: Binding(get: { state.withinSelection != nil }, set: { _ in model.toggleFindWithinSelection() }))
                } label: { Image(systemName: "slider.horizontal.3") }.menuStyle(.borderlessButton).fixedSize().help("Find options: \(state.summary)")
                Button { model.updateInspection { $0.motif.listVisible.toggle(); $0.navigationToken += 1 } } label: { Image(systemName: "list.bullet") }
                    .help("Show all matches").disabled((state.results?.hits.isEmpty ?? true) && state.featureMatches.isEmpty)
                Button { model.cycleMotif(-1) } label: { Image(systemName: "chevron.up") }.help("Previous match (⇧⌘G)")
                Button { model.cycleMotif(1) } label: { Image(systemName: "chevron.down") }.help("Next match (⌘G)")
                // Escape closes Find wherever focus sits in the window (canvas, map or field).
                Button { model.dismissMotifSearch() } label: { Image(systemName: "xmark") }.help("Close search (Escape)")
                    .keyboardShortcut(.cancelAction)
            }.buttonStyle(.borderless).padding(.horizontal, 12).frame(height: 38)
            if state.listVisible { FindResultList(model: model).frame(maxHeight: 170) }
        }
    }
}

/// Every match with its coordinates; clicking selects it.
private struct FindResultList: View {
    @ObservedObject var model: AppModel
    var body: some View {
        let state = model.motifState
        let features = model.active?.features ?? []
        ScrollViewReader { proxy in
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if !state.featureMatches.isEmpty {
                    ForEach(state.featureMatches, id: \.self) { id in
                        if let feature = features.first(where: { $0.id == id }) {
                            row(selected: model.selectedFeatureID == id, text: "\(feature.displayLabel) · \(feature.type) · \(feature.rawLocation)") { model.chooseFeature(id, reveal: true) }
                        }
                    }
                } else if let hits = state.results?.hits {
                    ForEach(hits.indices, id: \.self) { index in
                        let hit = hits[index]
                        let span = hit.pieces.map { "\(($0.lowerBound + 1).formatted())–\($0.upperBound.formatted())" }.joined(separator: ", ")
                        row(selected: state.current == index, text: "\(index + 1).  \(span)  \(hit.reverse ? "−" : "+")" + (hit.edits > 0 ? "  \(hit.edits) edit\(hit.edits == 1 ? "" : "s")" : "") + (hit.label.map { "  \($0)" } ?? "")) {
                            model.selectMotifHit(index)
                        }.id(index)
                    }
                }
            }
        }.background(Color(nsColor: .controlBackgroundColor))
        .onAppear { if let current = state.current { proxy.scrollTo(current, anchor: .center) } }
        .onChange(of: state.current) { _, current in if let current { proxy.scrollTo(current, anchor: .center) } }
        }
    }
    private func row(selected: Bool, text: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text).font(.system(size: 11, design: .monospaced)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14).frame(height: 21).background(selected ? Color.accentColor.opacity(0.15) : Color.clear).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

/// Handle Return while the native field editor still owns the event and its modifiers.
private struct MotifTextField: NSViewRepresentable {
    let text: String
    var placeholder = "Find nucleotide sequence"
    let focusRequest: Int
    let onChange: (String) -> Void
    let onNavigate: (Int) -> Void
    let onClose: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.placeholderString = placeholder
        field.isBordered = false; field.drawsBackground = false
        field.font = .monospacedSystemFont(ofSize: 12,weight:.regular)
        field.cell?.isScrollable = true; field.cell?.wraps = false
        field.delegate = context.coordinator
        field.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        field.setAccessibilityIdentifier("motif-search")
        return field
    }
    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        if field.placeholderString != placeholder { field.placeholderString = placeholder }
        if context.coordinator.focusRequest != focusRequest {
            context.coordinator.focusRequest = focusRequest; field.requestFocus()
        }
    }
    final class Field: NSTextField {
        var pendingFocus = false
        func requestFocus() {
            guard let window else { pendingFocus = true; return }
            pendingFocus = false; window.makeFirstResponder(self); currentEditor()?.selectAll(nil)
        }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if pendingFocus { requestFocus() } }
    }
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: MotifTextField
        var focusRequest: Int?
        init(_ parent: MotifTextField) { self.parent = parent }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { parent.onChange(field.stringValue) }
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            let command = NSStringFromSelector(selector)
            if ["insertNewline:","insertLineBreak:","insertNewlineIgnoringFieldEditor:"].contains(command) {
                parent.onNavigate(NSApp.currentEvent?.modifierFlags.contains(.shift) == true || command == "insertLineBreak:" ? -1 : 1)
                return true
            }
            if command == "cancelOperation:" { parent.onClose(); return true }
            return false
        }
    }
}

/// A responder in the map's ancestor chain handles Copy only when that workspace owns focus.
struct SequenceCopyResponder: NSViewRepresentable {
    let focusRequest: Int
    let copy: (Bool) -> Void
    var searchCommand: ((Int) -> Void)? = nil
    /// Shift-arrow selection and Delete for the selected feature on maps.
    var canvasAction: ((CanvasAction) -> Void)? = nil
    var selectedFeatureID: String? = nil
    func makeNSView(context: Context) -> CopyView { let view = CopyView(); view.action = copy; view.searchCommand = searchCommand; return view }
    func updateNSView(_ view: CopyView, context: Context) {
        view.action = copy; view.searchCommand = searchCommand; view.canvasAction = canvasAction; view.selectedFeatureID = selectedFeatureID
        if view.token != focusRequest { view.token = focusRequest; DispatchQueue.main.async { view.window?.makeFirstResponder(view) } }
    }
    final class CopyView: NSView {
        var action: ((Bool) -> Void)?; var token = 0
        var searchCommand: ((Int) -> Void)?
        var canvasAction: ((CanvasAction) -> Void)?
        var selectedFeatureID: String?
        override func keyDown(with event: NSEvent) {
            let shift = event.modifierFlags.contains(.shift)
            switch event.keyCode {
            // Without a search (a read-only snapshot map), Return and Esc reach the window's default and cancel buttons.
            case 36 where searchCommand != nil, 76 where searchCommand != nil: searchCommand?(shift ? -1 : 1)
            case 53 where searchCommand != nil: searchCommand?(0)
            case 123 where shift, 124 where shift: canvasAction?(.extendSelection(event.keyCode == 123 ? -1 : 1))
            case 125 where shift, 126 where shift: canvasAction?(.extendSelection(event.keyCode == 126 ? -10 : 10))
            case 115 where shift, 119 where shift: canvasAction?(.extendSelectionToEnd(event.keyCode == 119))
            case 51, 117:
                if let selectedFeatureID, let canvasAction { canvasAction(.deleteFeature(selectedFeatureID)) } else { super.keyDown(with: event) }
            default: super.keyDown(with: event)
            }
        }
        override var acceptsFirstResponder: Bool { true }
        @objc func copy(_ sender: Any?) { action?(false) }
        @objc func copyReverseComplement(_ sender: Any?) { action?(true) }
    }
}
