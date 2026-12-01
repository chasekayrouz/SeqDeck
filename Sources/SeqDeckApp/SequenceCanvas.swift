import AppKit
import SwiftUI
import SeqDeckCore

/// Hover readouts change on every pointer move. They live outside AppModel so a
/// mouse move never republishes the workspace or re-renders the canvases.
@MainActor final class HoverState: ObservableObject {
    @Published private(set) var text: String?
    func set(_ value: String?) { if text != value { text = value } }
}

struct SequenceCanvas: NSViewRepresentable {
    let record: DNARecord
    var selection: SequenceSelection? = nil
    var motifForward: [Range<Int>] = []
    var motifReverse: [Range<Int>] = []
    var navigationToken = 0
    var focusRequest = 0
    var options = SequenceDisplayOptions()
    var uniqueEnzymes: Set<String> = []
    var hover: HoverState? = nil
    var viewport: ViewportState? = nil
    var hiddenFeatures: Set<String> = []
    /// ORF arrows and reading-frame translations (see `analysisLanes(_:)`).
    var analysis = AnalysisLaneInput()
    var onAction: ((CanvasAction) -> Void)? = nil
    var onBase: ((Int, Bool) -> Void)? = nil
    var onFeatureGesture: ((String, Bool) -> Void)? = nil
    var onCodon: ((String, [Int]) -> Void)? = nil
    var onCopy: ((Bool) -> Void)? = nil
    var onSearchCommand: ((Int) -> Void)? = nil
    var selectedRange: Range<Int>? = nil
    var selectedFeatureID: String? = nil
    var sites: [RestrictionSite] = []
    var selectedSite: RestrictionSite? = nil
    var selectedFragment: DigestFragment? = nil
    let onSelection: (Range<Int>?) -> Void
    var onFeatureSelection: (String?) -> Void = { _ in }
    var onSiteSelection: (RestrictionSite) -> Void = { _ in }
    /// Selection handles and boundary dragging.
    var direct = DirectEditing()
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = SequenceScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.documentView = NucleotideView()
        updateNSView(scroll, context: context)
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let canvas = scroll.documentView as? NucleotideView else { return }
        canvas.configure(options: options, uniqueEnzymes: uniqueEnzymes, hover: hover, onCodon: onCodon,
                         motifForward: motifForward, motifReverse: motifReverse, hiddenFeatures: hiddenFeatures, viewport: viewport, onAction: onAction)
        canvas.setRecord(record, selection: selection, navigationToken: navigationToken, focusRequest: focusRequest, onBase: onBase, onFeatureGesture: onFeatureGesture, onCopy: onCopy, onSearchCommand: onSearchCommand, selectedRange: selectedRange, selectedFeatureID: selectedFeatureID,
                         sites: sites, selectedSite: selectedSite, selectedFragment: selectedFragment, onSelection: onSelection,
                         onFeatureSelection: onFeatureSelection, onSiteSelection: onSiteSelection)
        canvas.configureDirect(direct)
        canvas.setAnalysisLanes(analysis)
    }
}

/// The clip viewport determines wrapping; the document never imposes a fixed width.
final class SequenceScrollView: NSScrollView {
    override func layout() {
        super.layout()
        (documentView as? NucleotideView)?.fit(width: contentSize.width)
    }
    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        (documentView as? NucleotideView)?.reportViewport()
    }
}

/// Canvas gestures the model performs; the canvas never mutates records itself.
enum CanvasAction {
    case editFeature(String), deleteFeature(String), hideFeature(String), hideType(String)
    case copySelection(reverse: Bool), copyFeature(String, reverse: Bool), copyTranslation(String)
    case annotateSelection, findEnzymesInSelection, useSelectionForFind
    case extendSelection(Int), extendSelectionToEnd(Bool)
    case showSiteInDigests(RestrictionSite)
    case zoom(Double)
    case zoomToSelection
    case annotateFromLibrary
    case analysis(AnalysisAction)
    case copyAs(SelectionCopyFormat), exportSelection
    case image(ImageExportAction)
    case featurePaste(FeaturePasteAction)
    /// Edit DNA and record DNA operations (DNAOperationsModel.swift).
    case dnaOperation(DNAOperationAction)
}

/// Transparent AppKit layer over a SwiftUI canvas that claims only right-clicks (and
/// Control-clicks) so a context menu can be built for the exact object under the pointer.
struct ContextMenuLayer: NSViewRepresentable {
    let menu: (CGPoint, NSWindow?) -> NSMenu?
    func makeNSView(context: Context) -> Layer { let view = Layer(); view.provider = menu; return view }
    func updateNSView(_ view: Layer, context: Context) { view.provider = menu }
    final class Layer: NSView {
        var provider: ((CGPoint, NSWindow?) -> NSMenu?)?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent, event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) else { return nil }
            return super.hitTest(point)
        }
        override func menu(for event: NSEvent) -> NSMenu? { provider?(convert(event.locationInWindow, from: nil), window) }
    }
}

final class NucleotideView: NSView {
    private struct Track {
        let id: String; let range: Range<Int>; let strand: Strand; let lane: Int
        let startsHere: Bool; let endsHere: Bool; let partialLower: Bool; let partialUpper: Bool; let finalPiece: Bool
    }
    private struct SiteLabel { let site: RestrictionSite; let x: CGFloat; let lane: Int; let width: CGFloat }
    private struct Marker { let id: String; let bond: Int }
    private struct Row {
        let range: Range<Int>; let y: CGFloat; let baseY: CGFloat; let height: CGFloat
        let tracks: [Track]; let offsets: [CGFloat]; let labels: [SiteLabel]
        let cuts: [RestrictionSite]; let markers: [Marker]
    }
    private enum HoverTarget: Equatable {
        case none, base(Int), feature(String, Int), residue(String, Int), site(String), marker(String)
        case lane(SequenceAnalysisLanes.Hit)
    }
    // Typography and geometry. Bases are drawn a whole row at a time with kerning so
    // each glyph occupies exactly one base cell, instead of one text draw per base.
    private var baseFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .medium)
    private let rulerFont = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
    private let numberFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    private var residueFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
    private let residueNumberFont = NSFont.monospacedSystemFont(ofSize: 8, weight: .regular)
    private let labelFont = NSFont.systemFont(ofSize: 11, weight: .medium)
    private let uniqueLabelFont = NSFont.systemFont(ofSize: 11, weight: .bold)
    private var glyphAdvance: CGFloat = ("M" as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .medium)]).width
    /// Height of one strand's base row and of the residue band; both scale with zoom.
    private var strand: CGFloat = 19
    private var residueHeight: CGFloat = 18
    private var basesHeight: CGFloat { options.showComplement ? strand * 2 : strand }
    private static let paragraphs: [NSTextAlignment: NSParagraphStyle] = Dictionary(uniqueKeysWithValues: [NSTextAlignment.left, .center, .right].map { alignment in
        let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingTail; style.alignment = alignment
        return (alignment, style.copy() as! NSParagraphStyle)
    })
    private var translatedLane: CGFloat { 19 + 3 + residueHeight + 14 }
    private let plainLane: CGFloat = 24

    private var recordID = ""
    private var recordInTrash = false
    private var sequenceChecksum = ""
    private var bases: [UInt8] = []
    private var circular = false
    private var allFeatures: [SequenceFeature] = []
    /// Features drawn: all features minus hidden IDs. Hidden ones stay inspectable elsewhere.
    private var features: [SequenceFeature] = []
    private var hiddenFeatures: Set<String> = []
    private weak var viewport: ViewportState?
    private var onAction: ((CanvasAction) -> Void)?
    private var featureSegments: [[FeatureSegment]] = []
    private var featureByID: [String: SequenceFeature] = [:]
    private var directional: [String: Bool] = [:]
    private var joinGaps: [String: [(from: Int, to: Int)]] = [:]
    private var translations: [String: FeatureTranslation] = [:]
    /// Every codon nucleotide position sorted by coordinate, built lazily for features drawn,
    /// so codons split by joins or the origin are found from any of their bases.
    private var codonIndex: [String: [(position: Int, codon: Int)]] = [:]
    private var rows: [Row] = []
    /// A boundary grip visits at most two endpoint rows; retain only the selected
    /// feature's pieces so hover does not scan every overlapping feature again.
    private var directTrackFeatureID = ""
    private var directTracksByRow: [Int: [Track]] = [:]
    private(set) var columns = 60
    private var baseWidth: CGFloat = 9
    private let left: CGFloat = 62
    private var selected: Range<Int>?
    private var selection: SequenceSelection?
    private var motifForward: [Range<Int>] = []
    private var motifReverse: [Range<Int>] = []
    private var navigationToken = -1
    private var focusRequest: Int?
    private var options = SequenceDisplayOptions()
    private var uniqueEnzymes: Set<String> = []
    private weak var hover: HoverState?
    private var onBase: ((Int, Bool) -> Void)?
    private var onFeatureGesture: ((String, Bool) -> Void)?
    private var onCodon: ((String, [Int]) -> Void)?
    private var onCopy: ((Bool) -> Void)?
    private var onSearchCommand: ((Int) -> Void)?
    private var selectedFeature: String?
    private var sites: [RestrictionSite] = []
    private var selectedSite: RestrictionSite?
    private var selectedFragment: DigestFragment?
    private var anchor = 0
    private var draggingBases = false
    private var onSelection: ((Range<Int>?) -> Void)?
    private var onFeatureSelection: ((String?) -> Void)?
    private var onSiteSelection: ((RestrictionSite) -> Void)?
    private var hoverTarget = HoverTarget.none
    private var hoverCard: (lines: [String], rect: CGRect)?
    /// Selection handles and boundary drags (SelectionHandles.swift).
    let directState = CanvasDirectState()
    /// ORF and frame-translation lanes; see the extension at the end of this file.
    private let lanes = SequenceAnalysisLanes()
    /// Off while drawing for image export, whose background is an export option.
    var paintsBackground = true
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    func configure(options: SequenceDisplayOptions, uniqueEnzymes: Set<String>, hover: HoverState?, onCodon: ((String, [Int]) -> Void)?,
                   motifForward: [Range<Int>], motifReverse: [Range<Int>], hiddenFeatures: Set<String> = [], viewport: ViewportState? = nil,
                   onAction: ((CanvasAction) -> Void)? = nil) {
        let hiddenChanged = hiddenFeatures != self.hiddenFeatures
        let relayout = !options.sameLayout(as: self.options) || hiddenFeatures != self.hiddenFeatures
        let redraw = relayout || options != self.options || uniqueEnzymes != self.uniqueEnzymes || motifForward != self.motifForward || motifReverse != self.motifReverse
        let rezoom = options.zoom != self.options.zoom
        self.options = options; self.uniqueEnzymes = uniqueEnzymes; self.hover = hover; self.onCodon = onCodon
        self.motifForward = motifForward; self.motifReverse = motifReverse
        self.viewport = viewport; self.onAction = onAction
        if rezoom { applyZoom() }
        if hiddenFeatures != self.hiddenFeatures { self.hiddenFeatures = hiddenFeatures; filterFeatures() }
        if relayout && !recordID.isEmpty {
            let topBase = rows.isEmpty ? 0 : rows[rowIndex(visibleRect.minY)].range.lowerBound
            let width = max(320, enclosingScrollView?.contentSize.width ?? frame.width)
            // Same wrapping (and hence base width): reuse tracks and only recompute heights.
            if !hiddenChanged && columnCount(width) == columns { reflow(width: width) }
            else { rebuild(width: width) }
            if !rows.isEmpty { reveal(topBase) }
        }
        if redraw { needsDisplay = true }
    }
    private func applyZoom() {
        let z = CGFloat(min(max(options.zoom, ViewSetting.zoomRange.lowerBound), ViewSetting.zoomRange.upperBound))
        baseFont = NSFont.monospacedSystemFont(ofSize: (13 * z).rounded(), weight: .medium)
        residueFont = NSFont.monospacedSystemFont(ofSize: (11 * min(z, 1.6)).rounded(), weight: .semibold)
        glyphAdvance = ("M" as NSString).size(withAttributes: [.font: baseFont]).width
        strand = (19 * z).rounded()
        residueHeight = (18 * max(1, min(z, 1.6))).rounded()
    }
    private func filterFeatures() {
        features = hiddenFeatures.isEmpty ? allFeatures : allFeatures.filter { !hiddenFeatures.contains($0.id) }
        featureSegments = features.map { $0.location.segments }
    }
    /// Publishes the visible base range (for the split view's map indicator).
    func reportViewport() {
        guard let viewport, !rows.isEmpty else { return }
        let first = rows[rowIndex(visibleRect.minY)].range.lowerBound, last = rows[rowIndex(visibleRect.maxY)].range.upperBound
        viewport.set(first..<max(first + 1, last))
    }

    func setRecord(_ record: DNARecord, selection: SequenceSelection? = nil, motifCoverage: [Range<Int>]? = nil, navigationToken: Int = 0, focusRequest: Int = 0,
                   onBase: ((Int, Bool) -> Void)? = nil, onFeatureGesture: ((String, Bool) -> Void)? = nil, onCopy: ((Bool) -> Void)? = nil, onSearchCommand: ((Int) -> Void)? = nil, selectedRange: Range<Int>? = nil, selectedFeatureID: String? = nil,
                   sites: [RestrictionSite] = [], selectedSite: RestrictionSite? = nil, selectedFragment: DigestFragment? = nil,
                   onSelection: @escaping (Range<Int>?) -> Void, onFeatureSelection: @escaping (String?) -> Void = { _ in },
                   onSiteSelection: @escaping (RestrictionSite) -> Void = { _ in }) {
        self.onSelection = onSelection; self.onFeatureSelection = onFeatureSelection; self.onSiteSelection = onSiteSelection
        let navigate = self.navigationToken != navigationToken
        self.navigationToken = navigationToken
        let changedSelection = self.selection != selection || selected != selectedRange || selectedFeature != selectedFeatureID
        self.selection = selection
        if let motifCoverage { motifForward = motifCoverage; motifReverse = motifCoverage }
        self.onBase = onBase; self.onFeatureGesture = onFeatureGesture; self.onCopy = onCopy; self.onSearchCommand = onSearchCommand
        if let previous = self.focusRequest, previous != focusRequest { DispatchQueue.main.async { [weak self] in guard let self else { return }; self.window?.makeFirstResponder(self) } }
        self.focusRequest = focusRequest
        selected = selectedRange; selectedFeature = selectedFeatureID
        recordInTrash = record.summary.deletedAt != nil
        let newRecord = recordID != record.id || sequenceChecksum != record.sha256
        let newSites = self.sites.map(\.id) != sites.map(\.id)
        let navigateSite = self.selectedSite?.id != selectedSite?.id
        let navigateFragment = self.selectedFragment?.id != selectedFragment?.id
        self.sites = sites; self.selectedSite = selectedSite; self.selectedFragment = selectedFragment
        if newRecord {
            recordID = record.id; sequenceChecksum = record.sha256; bases = Array(record.bases.utf8); allFeatures = record.features; circular = record.topology == .circular
            filterFeatures()
            featureByID = Dictionary(allFeatures.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            directional = Dictionary(allFeatures.map { ($0.id, VisualizationStyle.isDirectional($0)) }, uniquingKeysWith: { first, _ in first })
            joinGaps = [:]
            for feature in allFeatures {
                let gaps = VisualizationStyle.joinGaps(feature, length: bases.count, circular: false)
                if !gaps.isEmpty { joinGaps[feature.id] = gaps }
            }
            translations = Dictionary(uniqueKeysWithValues: allFeatures.compactMap { feature in
                Translation.evaluate(feature, dna: bases).map { (feature.id, $0) }
            })
            codonIndex = [:]
            setHover(.none, card: nil)
        }
        if newRecord || newSites { rebuild(width: max(320, enclosingScrollView?.contentSize.width ?? 710)) }
        if newRecord { scroll(.zero); DispatchQueue.main.async { [weak self] in self?.reportViewport() } }
        if (navigate || newRecord), let start = selection?.ranges.first?.lowerBound { reveal(start) }
        else if navigateFragment, let selectedFragment { reveal(selectedFragment.start) }
        else if navigateSite, let selectedSite { reveal(selectedSite.topCut) }
        if newRecord || newSites || changedSelection || navigateSite || navigateFragment { needsDisplay = true }
        setAccessibilityElement(true); setAccessibilityRole(.textArea)
        setAccessibilityLabel("DNA sequence, \(bases.count) bases, read only")
    }
    func fit(width: CGFloat) {
        guard width > 100, abs(frame.width - width) > 0.5 else { return }
        let topBase = rows.isEmpty ? 0 : rows[rowIndex(visibleRect.minY)].range.lowerBound
        rebuild(width: width)
        if !rows.isEmpty { reveal(topBase) }
    }
    /// Ten-base groups when there is room; never squeeze glyphs into overlapping cells.
    private func columnCount(_ width: CGFloat) -> Int {
        let fit = max(1, Int((width - left - 24) / max(9, glyphAdvance + 2)))
        return fit >= 10 ? fit / 10 * 10 : fit
    }
    /// Recomputes row heights (track toggles, zoom with unchanged wrapping) without
    /// re-laying out features, labels or cut sites, which depend only on the columns.
    private func reflow(width: CGFloat) {
        directTracksByRow.removeAll(keepingCapacity: true)
        var y: CGFloat = 16
        rows = rows.map { row in
            var heights = [CGFloat](repeating: plainLane, count: row.offsets.count)
            if options.showTranslations {
                for track in row.tracks where !(translations[track.id]?.codons.isEmpty ?? true) { heights[track.lane] = translatedLane }
            }
            let lanes = (row.labels.map(\.lane).max() ?? -1) + 1
            var cursor = y + CGFloat(lanes) * 18 + (row.labels.isEmpty ? 0 : 12)
            var offsets = [CGFloat]()
            for height in heights { offsets.append(cursor); cursor += height }
            cursor += self.lanes.heightAbove(row: row.range.lowerBound / columns, residueHeight: residueHeight)
            let baseY = cursor + 9
            let height = baseY - y + basesHeight + self.lanes.heightBelow(residueHeight: residueHeight) + (options.showRuler ? 36 : 14)
            let result = Row(range: row.range, y: y, baseY: baseY, height: height, tracks: row.tracks, offsets: offsets,
                             labels: row.labels, cuts: row.cuts, markers: row.markers)
            y += height
            return result
        }
        frame = NSRect(x: 0, y: 0, width: width, height: max(y, enclosingScrollView?.contentSize.height ?? y))
        hoverCard = nil; needsDisplay = true
        DispatchQueue.main.async { [weak self] in self?.reportViewport() }
    }
    private func rebuild(width: CGFloat) {
        directTracksByRow.removeAll(keepingCapacity: true)
        columns = columnCount(width)
        baseWidth = (width - left - 24) / CGFloat(columns)
        rows = []; var y: CGFloat = 16
        let n = bases.count
        lanes.layout(columns: columns, length: n)
        var candidates = [[Int]](repeating: [], count: (n + columns - 1) / columns)
        for index in features.indices {
            var touched = Set<Int>()
            for span in featureSegments[index] where !span.range.isEmpty {
                for row in span.range.lowerBound / columns...(span.range.upperBound - 1) / columns { touched.insert(row) }
            }
            for row in touched { candidates[row].append(index) }
        }
        let betweens = features.flatMap { feature in feature.location.betweenSites.map { Marker(id: feature.id, bond: $0.right == 0 && $0.left == n - 1 ? n : $0.right) } }
        for start in stride(from: 0, to: n, by: columns) {
            let range = start..<min(start + columns, n)
            var occupied = [[Range<Int>]](), tracks = [Track](), heights = [CGFloat]()
            for index in candidates[start / columns] {
                let feature = features[index]
                let all = featureSegments[index]
                let indexed = all.indices.filter { all[$0].range.overlaps(range) }
                let spans = indexed.map { all[$0] }
                guard !spans.isEmpty else { continue }
                let clipped = spans.map { max(range.lowerBound, $0.range.lowerBound)..<min(range.upperBound, $0.range.upperBound) }
                // Reserve in-row join gaps so connectors never cross another feature in this lane.
                let reserved = clipped + (joinGaps[feature.id] ?? []).filter { $0.from >= range.lowerBound && $0.to <= range.upperBound }.map { $0.from..<$0.to }
                let lane = occupied.firstIndex { used in !used.contains { a in reserved.contains { a.overlaps($0) } } } ?? occupied.count
                if lane == occupied.count { occupied.append([]); heights.append(plainLane) }
                occupied[lane].append(contentsOf: reserved)
                if options.showTranslations, !(translations[feature.id]?.codons.isEmpty ?? true) { heights[lane] = translatedLane }
                for ((index, span), clip) in zip(zip(indexed, spans), clipped) {
                    tracks.append(Track(id: feature.id, range: clip, strand: span.strand, lane: lane,
                                        startsHere: clip.lowerBound == span.range.lowerBound, endsHere: clip.upperBound == span.range.upperBound,
                                        partialLower: span.partialLower, partialUpper: span.partialUpper, finalPiece: index == all.count - 1))
                }
            }
            var labelEnds = [CGFloat](), labels = [SiteLabel]()
            for site in sites.filter({ range.contains($0.topCut) || ($0.topCut == n && range.upperBound == n) }).sorted(by: { $0.topCut < $1.topCut }) {
                let w = VisualizationStyle.textWidth(site.enzyme.name, size: 11, weight: uniqueEnzymes.contains(site.enzyme.name) ? .bold : .medium) + 8
                let px = min(width - w - 12, max(left, x(min(site.topCut, range.upperBound - 1) - start)))
                let lane = labelEnds.firstIndex { $0 + 6 <= px } ?? labelEnds.count
                if lane == labelEnds.count { labelEnds.append(0) }; labelEnds[lane] = px + w
                labels.append(SiteLabel(site: site, x: px, lane: lane, width: w))
            }
            let cuts = sites.filter { site in
                let m = site.enzyme.recognition.utf8.count, a = site.recognitionStart, b = a + m
                let touches = { (lo: Int, hi: Int) in lo < range.upperBound && hi > range.lowerBound }
                return touches(a, b) || (b > n && touches(0, b - n)) || range.contains(site.topCut) || range.contains(site.bottomCut)
            }
            var cursor = y + CGFloat(labelEnds.count) * 18 + (labels.isEmpty ? 0 : 12)
            var offsets = [CGFloat]()
            for height in heights { offsets.append(cursor); cursor += height }
            let markers = betweens.filter { $0.bond >= range.lowerBound && $0.bond <= range.upperBound && ($0.bond != range.upperBound || range.upperBound == n) }
            cursor += lanes.heightAbove(row: start / columns, residueHeight: residueHeight)
            let baseY = cursor + 9
            let height = baseY - y + basesHeight + lanes.heightBelow(residueHeight: residueHeight) + (options.showRuler ? 36 : 14)
            rows.append(Row(range: range, y: y, baseY: baseY, height: height, tracks: tracks, offsets: offsets, labels: labels, cuts: cuts, markers: markers))
            y += height
        }
        frame = NSRect(x: 0, y: 0, width: width, height: max(y, enclosingScrollView?.contentSize.height ?? y))
        hoverCard = nil
        needsDisplay = true
        DispatchQueue.main.async { [weak self] in self?.reportViewport() }
    }
    private func x(_ column: Int) -> CGFloat { left + CGFloat(column) * baseWidth }
    private func rowIndex(_ y: CGFloat) -> Int {
        var low = 0, high = rows.count
        while low < high { let mid = (low + high) / 2; if rows[mid].y <= y { low = mid + 1 } else { high = mid } }
        return max(0, low - 1)
    }
    private func reveal(_ base: Int) {
        guard !rows.isEmpty else { return }
        scroll(NSPoint(x: 0, y: rows[min(rows.count - 1, max(0, base / columns))].y - 12))
    }
    private func trackRect(_ track: Track, row: Row) -> CGRect {
        CGRect(x: x(track.range.lowerBound - row.range.lowerBound), y: row.offsets[track.lane],
               width: max(3, CGFloat(track.range.count) * baseWidth), height: 19)
    }
    private func residueRect(_ track: Track, row: Row) -> CGRect {
        let bar = trackRect(track, row: row)
        return CGRect(x: bar.minX, y: bar.maxY + 3, width: bar.width, height: residueHeight)
    }
    /// Shared geometry for mounted-view acceptance; no biological state is changed.
    func featurePoint(_ id: String) -> CGPoint? {
        for row in rows { if let track = row.tracks.first(where: { $0.id == id }) { let r = trackRect(track, row: row); return CGPoint(x: r.midX, y: r.midY) } }
        return nil
    }
    #if DEBUG
    func basePoint(_ base: Int, complement: Bool = false) -> CGPoint? {
        guard let row = rows.first(where: { $0.range.contains(base) }) else { return nil }
        return CGPoint(x: x(base-row.range.lowerBound)+baseWidth/2,y:row.baseY+strand*(complement ? 1.5 : 0.5))
    }
    func residuePoint(featureID: String, codon: Int) -> CGPoint? {
        guard let translation = translations[featureID], translation.codons.indices.contains(codon) else { return nil }
        let middle = translation.codons[codon].positions[1]
        for row in rows where row.range.contains(middle) {
            if let track = row.tracks.first(where: { $0.id == featureID && $0.range.contains(middle) }) {
                let r = residueRect(track, row: row); return CGPoint(x: x(middle - row.range.lowerBound) + baseWidth / 2, y: r.midY)
            }
        }
        return nil
    }
    #endif
    private func drawText(_ value: String, rect: CGRect, font: NSFont, color: NSColor, alignment: NSTextAlignment = .left) {
        (value as NSString).draw(in: rect, withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: Self.paragraphs[alignment]!])
    }
    private var isDark: Bool { effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }

    // MARK: Drawing
    override func draw(_ dirtyRect: NSRect) {
        if paintsBackground { NSColor.textBackgroundColor.setFill(); dirtyRect.fill() }
        guard !rows.isEmpty, let cg = NSGraphicsContext.current?.cgContext else { return }
        let dark = isDark
        for row in rows[rowIndex(dirtyRect.minY)...rowIndex(dirtyRect.maxY)] {
            drawSiteLabels(row, cg: cg)
            drawTracks(row, cg: cg, dark: dark)
            lanes.draw(range: row.range, baseY: row.baseY, belowY: row.baseY + basesHeight, geometry: laneGeometry, cg: cg, dark: dark)
            drawHighlights(row)
            drawCutGlyphs(row, cg: cg)
            drawBases(row)
            drawMarkers(row, cg: cg)
            drawRuler(row, cg: cg)
        }
        drawDirectManipulation(dirtyRect)
        if let card = hoverCard, card.rect.intersects(dirtyRect) { drawCard(card.lines, rect: card.rect) }
    }
    private func drawSiteLabels(_ row: Row, cg: CGContext) {
        for label in row.labels {
            let sy = row.y + CGFloat(label.lane) * 18
            let color: NSColor = label.site.id == selectedSite?.id ? .systemOrange : .secondaryLabelColor
            drawText(label.site.enzyme.name, rect: CGRect(x: label.x, y: sy, width: label.width, height: 15),
                     font: uniqueEnzymes.contains(label.site.enzyme.name) ? uniqueLabelFont : labelFont, color: color)
            let px = x(label.site.topCut - row.range.lowerBound)
            cg.setStrokeColor(color.withAlphaComponent(0.5).cgColor); cg.setLineWidth(0.7)
            cg.move(to: CGPoint(x: label.x + 4, y: sy + 15)); cg.addLine(to: CGPoint(x: px, y: row.baseY - 3)); cg.strokePath()
        }
    }
    private func drawTracks(_ row: Row, cg: CGContext, dark: Bool) {
        // Join connectors (intron-style peaks; dashed for order) sit beneath feature bodies.
        var lanes = [String: Int]()
        for track in row.tracks where lanes[track.id] == nil { lanes[track.id] = track.lane }
        cg.setStrokeColor(NSColor.secondaryLabelColor.cgColor); cg.setLineWidth(1)
        for (id, lane) in lanes {
            guard let gaps = joinGaps[id] else { continue }
            let ordered = featureByID[id]?.location.containsOrder ?? false
            cg.setLineDash(phase: 0, lengths: ordered ? [3, 3] : [])
            for gap in gaps where gap.from >= row.range.lowerBound && gap.to <= row.range.upperBound {
                let a = x(gap.from - row.range.lowerBound), b = x(gap.to - row.range.lowerBound), y = row.offsets[lane]
                cg.move(to: CGPoint(x: a, y: y + 9.5)); cg.addLine(to: CGPoint(x: (a + b) / 2, y: y + 2)); cg.addLine(to: CGPoint(x: b, y: y + 9.5))
                cg.strokePath()
            }
        }
        cg.setLineDash(phase: 0, lengths: [])
        for track in row.tracks {
            guard let feature = featureByID[track.id] else { continue }
            let rect = trackRect(track, row: row)
            let color = VisualizationStyle.color(feature, type: feature.type, dark: dark, strand: track.strand)
            let ends = VisualizationStyle.ends(strand: track.strand, directional: directional[track.id] ?? true, startsHere: track.startsHere,
                                               endsHere: track.endsHere, partialLower: track.partialLower, partialUpper: track.partialUpper, finalPiece: track.finalPiece)
            cg.addPath(VisualizationStyle.glyph(rect, ends: ends).cgPath)
            cg.setFillColor(color.cgColor); cg.setStrokeColor((selectedFeature == track.id ? NSColor.controlAccentColor : color.blended(withFraction: 0.35, of: .black)!).cgColor)
            cg.setLineWidth(selectedFeature == track.id ? 2 : 0.7); cg.drawPath(using: .fillStroke)
            drawText(feature.displayLabel + (translations[track.id]?.disagrees == true ? " ⚠" : ""), rect: rect.insetBy(dx: 10, dy: 1),
                     font: labelFont, color: VisualizationStyle.labelColor(on: color), alignment: .center)
            if options.showTranslations, let translation = translations[track.id], !translation.codons.isEmpty { drawResidues(translation, track: track, row: row, cg: cg, dark: dark) }
        }
    }
    private func codons(of featureID: String) -> [(position: Int, codon: Int)] {
        if let cached = codonIndex[featureID] { return cached }
        var entries = [(position: Int, codon: Int)]()
        for (index, codon) in (translations[featureID]?.codons ?? []).enumerated() { for position in codon.positions { entries.append((position, index)) } }
        entries.sort { $0.position < $1.position }
        codonIndex[featureID] = entries; return entries
    }
    /// Distinct codons with at least one base in `range`, in coordinate order (binary search).
    private func codons(of featureID: String, touching range: Range<Int>) -> [Int] {
        let index = codons(of: featureID)
        var low = 0, high = index.count
        while low < high { let mid = (low + high) / 2; if index[mid].position < range.lowerBound { low = mid + 1 } else { high = mid } }
        var result = [Int](), seen = Set<Int>()
        while low < index.count && index[low].position < range.upperBound {
            if seen.insert(index[low].codon).inserted { result.append(index[low].codon) }
            low += 1
        }
        return result
    }
    private func drawResidues(_ translation: FeatureTranslation, track: Track, row: Row, cg: CGContext, dark: Bool) {
        let band = residueRect(track, row: row)
        let feature = featureByID[track.id]
        let initiation = !(feature?.location.partialEnds.start ?? true)
        for codonNumber in codons(of: track.id, touching: track.range) {
            let entry = (codon: codonNumber, position: 0)
            let codon = translation.codons[entry.codon]
            let inRow = codon.positions.filter { track.range.contains($0) }.sorted()
            guard !inRow.isEmpty else { continue }
            let residue = Character(codon.aminoAcid)
            let fill = VisualizationStyle.residueColor(residue, dark: dark)
            var runs = [ClosedRange<Int>]()
            for p in inRow { if let last = runs.last, last.upperBound + 1 == p { runs[runs.count - 1] = last.lowerBound...p } else { runs.append(p...p) } }
            for run in runs {
                let box = CGRect(x: x(run.lowerBound - row.range.lowerBound) + 0.5, y: band.minY, width: CGFloat(run.count) * baseWidth - 1, height: band.height)
                cg.addPath(CGPath(roundedRect: box, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
                cg.setFillColor(fill.cgColor)
                let start = entry.codon == 0 && initiation && residue == "M"
                if translation.disagrees || start {
                    cg.setStrokeColor((translation.disagrees ? NSColor.systemOrange : NSColor.labelColor).cgColor); cg.setLineWidth(start ? 1.6 : 1)
                    cg.drawPath(using: .fillStroke)
                } else { cg.fillPath() }
            }
            let textColor = VisualizationStyle.labelColor(on: fill)
            let contiguous = inRow.count == 3 && inRow[2] - inRow[0] == 2
            if options.threeLetter && contiguous {
                drawText(Translation.threeLetter(residue), rect: CGRect(x: x(inRow[0] - row.range.lowerBound), y: band.minY + 2, width: baseWidth * 3, height: 15),
                         font: residueFont, color: textColor, alignment: .center)
            } else if track.range.contains(codon.positions[1]) {
                drawText(codon.aminoAcid, rect: CGRect(x: x(codon.positions[1] - row.range.lowerBound) - 4, y: band.minY + 2, width: baseWidth + 8, height: 15),
                         font: residueFont, color: textColor, alignment: .center)
            }
            let number = entry.codon + 1
            if (number == 1 || number % 10 == 0) && track.range.contains(codon.positions[1]) {
                drawText("\(number)", rect: CGRect(x: x(codon.positions[1] - row.range.lowerBound) - 14, y: band.maxY + 1, width: baseWidth + 28, height: 11),
                         font: residueNumberFont, color: .tertiaryLabelColor, alignment: .center)
            }
        }
    }
    /// Overlap of two ranges, or nil; never forms an inverted Range.
    private func intersect(_ a: Range<Int>, _ b: Range<Int>) -> Range<Int>? {
        let lower = max(a.lowerBound, b.lowerBound), upper = min(a.upperBound, b.upperBound)
        return lower < upper ? lower..<upper : nil
    }
    /// Contiguous column runs of `ranges` (sorted, disjoint) inside the row.
    private func clip(_ ranges: [Range<Int>], to row: Range<Int>) -> [Range<Int>] {
        var low = 0, high = ranges.count
        while low < high { let mid = (low + high) / 2; if ranges[mid].upperBound <= row.lowerBound { low = mid + 1 } else { high = mid } }
        var result = [Range<Int>]()
        var i = low
        while i < ranges.count && ranges[i].lowerBound < row.upperBound {
            if let r = intersect(ranges[i], row) { result.append(r) }
            i += 1
        }
        return result
    }
    private func selectedRuns(_ row: Range<Int>) -> [Range<Int>] {
        var ranges = selection?.ranges ?? []
        if let selected { ranges.append(selected) }
        if let fragment = selectedFragment {
            if fragment.length == bases.count { ranges.append(0..<bases.count) }
            else if fragment.wrapsOrigin { ranges += [fragment.start..<bases.count, 0..<fragment.end] }
            else { ranges.append(fragment.start..<fragment.end) }
        }
        return ranges.compactMap { intersect($0, row) }
    }
    private func drawHighlights(_ row: Row) {
        func fill(_ runs: [Range<Int>], y: CGFloat, height: CGFloat, color: NSColor) {
            color.setFill()
            for r in runs { CGRect(x: x(r.lowerBound - row.range.lowerBound), y: y, width: CGFloat(r.count) * baseWidth, height: height).fill() }
        }
        let motif = NSColor.systemYellow.withAlphaComponent(0.34)
        fill(clip(motifForward, to: row.range), y: row.baseY, height: strand, color: motif)
        if options.showComplement { fill(clip(motifReverse, to: row.range), y: row.baseY + strand, height: strand, color: motif) }
        fill(selectedRuns(row.range), y: row.baseY, height: basesHeight, color: .selectedTextBackgroundColor)
    }
    private func drawBases(_ row: Row) {
        let slice = bases[row.range]
        let selectedRuns = selectedRuns(row.range)
        let kern = baseWidth - glyphAdvance
        let origin = x(0) + (baseWidth - glyphAdvance) / 2
        for complement in options.showComplement ? [false, true] : [false] {
            let letters = complement ? slice.map(DNAAlphabet.complement) : Array(slice)
            let shown = options.lowercase ? letters.map { $0 >= 65 && $0 <= 90 ? $0 + 32 : $0 } : letters
            let text = NSMutableAttributedString(string: String(decoding: shown, as: UTF8.self),
                attributes: [.font: baseFont, .kern: kern, .foregroundColor: complement ? NSColor.secondaryLabelColor : NSColor.labelColor])
            if options.baseColors != .none {
                var start = 0
                while start < letters.count {
                    let color = VisualizationStyle.baseColor(letters[start], mode: options.baseColors, complement: complement)
                    var end = start + 1
                    while end < letters.count && VisualizationStyle.baseColor(letters[end], mode: options.baseColors, complement: complement) == color { end += 1 }
                    text.addAttribute(.foregroundColor, value: color, range: NSRange(location: start, length: end - start))
                    start = end
                }
            }
            for run in selectedRuns {
                text.addAttribute(.foregroundColor, value: NSColor.selectedTextColor, range: NSRange(location: run.lowerBound - row.range.lowerBound, length: run.count))
            }
            text.draw(at: CGPoint(x: origin, y: row.baseY + (complement ? strand : 0) + (strand - baseFont.boundingRectForFont.height) / 2))
        }
        drawText("\(row.range.lowerBound + 1)", rect: CGRect(x: 4, y: row.baseY + (strand - 16) / 2, width: left - 15, height: 18), font: numberFont, color: .secondaryLabelColor, alignment: .right)
        drawText("5′ → 3′", rect: CGRect(x: 3, y: row.baseY - 13, width: left - 10, height: 13), font: .systemFont(ofSize: 9), color: .secondaryLabelColor, alignment: .right)
        if options.showComplement { drawText("3′ ← 5′", rect: CGRect(x: 3, y: row.baseY + strand + 1, width: left - 10, height: 14), font: .systemFont(ofSize: 9), color: .secondaryLabelColor, alignment: .right) }
    }
    /// Recognition box on both strands, then the staggered cut: top-strand bond, the
    /// single-stranded overhang between strands, and the bottom-strand bond.
    private func drawCutGlyphs(_ row: Row, cg: CGContext) {
        let n = bases.count
        for site in row.cuts {
            let focused = site.id == selectedSite?.id
            let color = focused ? NSColor.systemOrange : NSColor.systemOrange.withAlphaComponent(0.55)
            let m = site.enzyme.recognition.utf8.count
            var pieces = [site.recognitionStart..<min(n, site.recognitionStart + m)]
            if site.recognitionStart + m > n { pieces.append(0..<(site.recognitionStart + m - n)) }
            for piece in pieces {
                guard let c = intersect(piece, row.range) else { continue }
                let box = CGRect(x: x(c.lowerBound - row.range.lowerBound), y: row.baseY - 1, width: CGFloat(c.count) * baseWidth, height: basesHeight + 2)
                cg.addPath(CGPath(roundedRect: box, cornerWidth: 3, cornerHeight: 3, transform: nil))
                cg.setFillColor(NSColor.systemOrange.withAlphaComponent(focused ? 0.12 : 0.06).cgColor)
                cg.setStrokeColor(color.cgColor); cg.setLineWidth(focused ? 1.2 : 0.8); cg.drawPath(using: .fillStroke)
            }
            func local(_ bond: Int) -> CGFloat? {
                if bond >= row.range.lowerBound && bond <= row.range.upperBound { return x(bond - row.range.lowerBound) }
                if bond == 0 && circular && row.range.upperBound == n { return x(row.range.count) }
                return nil
            }
            let mid = row.baseY + (options.showComplement ? strand : strand / 2)
            cg.setStrokeColor((focused ? NSColor.systemOrange : NSColor.labelColor.withAlphaComponent(0.75)).cgColor); cg.setLineWidth(focused ? 1.8 : 1.2)
            let top = local(site.topCut), bottom = local(site.bottomCut)
            if let top { cg.move(to: CGPoint(x: top, y: row.baseY)); cg.addLine(to: CGPoint(x: top, y: mid)) }
            if let bottom, options.showComplement { cg.move(to: CGPoint(x: bottom, y: mid)); cg.addLine(to: CGPoint(x: bottom, y: row.baseY + basesHeight)) }
            // The single-stranded span runs forward from the top (5′) or bottom (3′) cut for the
            // enzyme's stagger, split at a circular origin and clipped to this row.
            let stagger = abs(site.enzyme.topOffset - site.enzyme.bottomOffset)
            if stagger > 0 && stagger < n {
                let from = site.overhang.isFivePrime ? site.topCut : site.bottomCut
                let spans = from + stagger <= n ? [from...(from + stagger)] : [from...n, 0...(from + stagger - n)]
                for span in spans {
                    let lo = max(span.lowerBound, row.range.lowerBound), hi = min(span.upperBound, row.range.upperBound)
                    if hi > lo { cg.move(to: CGPoint(x: x(lo - row.range.lowerBound), y: mid)); cg.addLine(to: CGPoint(x: x(hi - row.range.lowerBound), y: mid)) }
                }
            }
            cg.strokePath()
        }
    }
    private func drawMarkers(_ row: Row, cg: CGContext) {
        for marker in row.markers {
            let px = x(marker.bond - row.range.lowerBound)
            let color = selectedFeature == marker.id ? NSColor.controlAccentColor : NSColor.systemPink
            cg.setFillColor(color.cgColor)
            cg.move(to: CGPoint(x: px, y: row.baseY - 1)); cg.addLine(to: CGPoint(x: px - 4, y: row.baseY - 8)); cg.addLine(to: CGPoint(x: px + 4, y: row.baseY - 8)); cg.closePath(); cg.fillPath()
            cg.setStrokeColor(color.withAlphaComponent(0.8).cgColor); cg.setLineWidth(1)
            cg.move(to: CGPoint(x: px, y: row.baseY - 1)); cg.addLine(to: CGPoint(x: px, y: row.baseY + basesHeight)); cg.strokePath()
        }
    }
    private func drawRuler(_ row: Row, cg: CGContext) {
        guard options.showRuler else { return }
        let rulerY = row.baseY + basesHeight + lanes.heightBelow(residueHeight: residueHeight) + 5
        cg.setStrokeColor(NSColor.separatorColor.cgColor); cg.setLineWidth(0.7)
        cg.move(to: CGPoint(x: left, y: rulerY)); cg.addLine(to: CGPoint(x: x(row.range.count), y: rulerY)); cg.strokePath()
        for coordinate in stride(from: ((row.range.lowerBound / 10) + 1) * 10, through: row.range.upperBound, by: 10) {
            let px = x(coordinate - row.range.lowerBound) - baseWidth / 2
            cg.move(to: CGPoint(x: px, y: rulerY)); cg.addLine(to: CGPoint(x: px, y: rulerY + 4)); cg.strokePath()
            drawText("\(coordinate)", rect: CGRect(x: px - 22, y: rulerY + 6, width: 44, height: 15), font: rulerFont, color: .secondaryLabelColor, alignment: .center)
        }
    }
    private func drawCard(_ lines: [String], rect: CGRect) {
        let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        NSColor.windowBackgroundColor.withAlphaComponent(0.97).setFill(); path.fill()
        NSColor.separatorColor.setStroke(); path.lineWidth = 1; path.stroke()
        var y = rect.minY + 6
        for (index, line) in lines.enumerated() {
            drawText(line, rect: CGRect(x: rect.minX + 9, y: y, width: rect.width - 18, height: 15),
                     font: index == 0 ? .systemFont(ofSize: 11, weight: .semibold) : .systemFont(ofSize: 11), color: index == 0 ? .labelColor : .secondaryLabelColor)
            y += 16
        }
    }

    // MARK: Hit testing and hover
    private func index(at point: NSPoint) -> Int {
        let row = rows[rowIndex(point.y)]
        return min(row.range.upperBound - 1, max(row.range.lowerBound, row.range.lowerBound + Int((point.x - left) / baseWidth)))
    }
    private func codon(featureID: String, at position: Int) -> Int? {
        guard let translation = translations[featureID] else { return nil }
        return codons(of: featureID, touching: position..<(position + 1)).first { translation.codons[$0].positions.contains(position) }
    }
    private func target(at point: NSPoint) -> HoverTarget {
        guard !rows.isEmpty else { return .none }
        let row = rows[rowIndex(point.y)]
        if let label = row.labels.first(where: { CGRect(x: $0.x, y: row.y + CGFloat($0.lane) * 18, width: $0.width, height: 16).contains(point) }) { return .site(label.site.id) }
        if let hit = lanes.hit(point, range: row.range, baseY: row.baseY, belowY: row.baseY + basesHeight, geometry: laneGeometry) { return .lane(hit) }
        for track in row.tracks.reversed() {
            if trackRect(track, row: row).contains(point) { return .feature(track.id, index(at: point)) }
            if translations[track.id] != nil, residueRect(track, row: row).contains(point), let codon = codon(featureID: track.id, at: index(at: point)) {
                return .residue(track.id, codon)
            }
        }
        if point.y >= row.baseY - 9, point.y < row.baseY,
           let marker = row.markers.first(where: { abs(x($0.bond - row.range.lowerBound) - point.x) < 6 }) { return .marker(marker.id) }
        if point.y >= row.baseY, point.y <= row.baseY + basesHeight, point.x >= left, point.x <= x(row.range.count) {
            if let site = row.cuts.first(where: { site in [site.topCut, site.bottomCut].contains { abs(x($0 - row.range.lowerBound) - point.x) < 3 } }) { return .site(site.id) }
            return .base(index(at: point))
        }
        return .none
    }
    private func range(_ feature: SequenceFeature) -> String {
        let count = feature.location.segments.reduce(0) { $0 + $1.range.count }
        let strand = Set(feature.location.segments.map(\.strand))
        return "\(feature.rawLocation) · \(count.formatted()) bp" + (strand.count == 1 ? (strand.first == .forward ? " · forward" : " · reverse") : "")
    }
    private func featuresAt(_ base: Int) -> [String] {
        guard base >= 0, base < bases.count, !rows.isEmpty else { return [] }
        let row = rows[base / columns]
        var seen = Set<String>()
        return row.tracks.filter { $0.range.contains(base) && seen.insert($0.id).inserted }.compactMap { featureByID[$0.id]?.displayLabel }
    }
    private func describe(_ target: HoverTarget) -> (status: String?, card: [String]?) {
        switch target {
        case .none: return (nil, nil)
        case .base(let base):
            let inside = featuresAt(base)
            return ("Position \((base + 1).formatted())" + (inside.isEmpty ? "" : " · " + inside.joined(separator: ", ")), nil)
        case .feature(let id, let base):
            guard let feature = featureByID[id] else { return (nil, nil) }
            let others = featuresAt(base).filter { $0 != feature.displayLabel }
            var lines = [feature.displayLabel, "\(feature.type) · \(range(feature))"]
            if let product = feature.values("product").first, product != feature.displayLabel { lines.append(product) }
            if !others.isEmpty { lines.append("Also at \((base + 1).formatted()): " + others.joined(separator: ", ")) }
            return ("Position \((base + 1).formatted()) · \(feature.displayLabel)", lines)
        case .residue(let id, let index):
            guard let feature = featureByID[id], let codon = translations[id]?.codons[index] else { return (nil, nil) }
            let residue = Character(codon.aminoAcid)
            let triplet = codon.positions.map { position -> UInt8 in
                let base = bases[position]
                return feature.location.segments.contains(where: { $0.strand == .reverse && $0.range.contains(position) }) ? DNAAlphabet.complement(base) : base
            }
            let reverse = feature.location.segments.first { $0.range.contains(codon.positions[0]) }?.strand == .reverse
            let pieces = SequenceSelection(codon: codon.positions, reverse: reverse, length: bases.count, circular: circular)?.ranges ?? []
            let span = pieces.map { $0.count == 1 ? ($0.lowerBound + 1).formatted() : "\(($0.lowerBound + 1).formatted())–\($0.upperBound.formatted())" }.joined(separator: ", ")
            let name = residue == "*" ? "Stop" : Translation.threeLetter(residue)
            return ("\(feature.displayLabel) · residue \(index + 1) · \(name) (\(residue))",
                    ["\(name) (\(residue)) · residue \(index + 1)", "Codon \(String(decoding: triplet, as: UTF8.self)) · bases \(span)", feature.displayLabel])
        case .site(let id):
            guard let site = sites.first(where: { $0.id == id }) else { return (nil, nil) }
            let overhang = site.overhangSequence(bases, topology: circular ? .circular : .linear)
            let ends = site.overhang.label + (overhang.isEmpty ? "" : " · \(overhang)")
            return ("\(site.enzyme.name) · cut \(site.cutLabel(length: bases.count, topology: circular ? .circular : .linear))",
                    ["\(site.enzyme.name)\(uniqueEnzymes.contains(site.enzyme.name) ? " · unique" : "")", "\(site.enzyme.recognition) · cut \(site.cutLabel(length: bases.count, topology: circular ? .circular : .linear))", ends])
        case .marker(let id):
            guard let feature = featureByID[id] else { return (nil, nil) }
            return (feature.displayLabel, [feature.displayLabel, "\(feature.type) · between bases · \(feature.rawLocation)"])
        case .lane(let hit): return lanes.describe(hit)
        }
    }
    private func setHover(_ target: HoverTarget, card: [String]?, at point: NSPoint = .zero) {
        let previous = hoverCard?.rect
        hoverTarget = target
        if let card {
            let visible = visibleRect.insetBy(dx: 4, dy: 4)
            let width = min(340, visible.width, max(150, card.map { VisualizationStyle.textWidth($0, size: 11, weight: .semibold) }.max()! + 22))
            let height = CGFloat(card.count) * 16 + 10
            var origin = CGPoint(x: point.x + 14, y: point.y + 18)
            if origin.x + width > visible.maxX { origin.x = point.x - width - 10 }
            if origin.y + height > visible.maxY { origin.y = point.y - height - 10 }
            origin.x = min(max(origin.x, visible.minX), visible.maxX - width)
            origin.y = min(max(origin.y, visible.minY), max(visible.minY, visible.maxY - height))
            hoverCard = (card, CGRect(origin: origin, size: CGSize(width: width, height: height)))
        } else { hoverCard = nil }
        if let previous { setNeedsDisplay(previous.insetBy(dx: -2, dy: -2)) }
        if let rect = hoverCard?.rect { setNeedsDisplay(rect.insetBy(dx: -2, dy: -2)) }
    }
    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if directHover(at: point) { if hoverTarget != .none || hoverCard != nil { setHover(.none, card: nil) }; return }
        let next = target(at: point)
        guard next != hoverTarget else { return }
        let info = describe(next)
        hover?.set(info.status)
        // Only redraw when the target changes; plain bases only update the status line.
        setHover(next, card: info.card, at: point)
    }
    override func mouseExited(with event: NSEvent) { hover?.set(nil); setHover(.none, card: nil); directHoverEnded() }
    override func scrollWheel(with event: NSEvent) { if hoverCard != nil { setHover(.none, card: nil) }; super.scrollWheel(with: event) }

    override func mouseDown(with event: NSEvent) {
        guard !rows.isEmpty else { return }
        window?.makeFirstResponder(self)
        if hoverCard != nil { setHover(.none, card: nil) }
        let point = convert(event.locationInWindow, from: nil), row = rows[rowIndex(point.y)]
        if beginDirectDrag(at: point, event: event) { draggingBases = false; return }
        if let label = row.labels.first(where: { CGRect(x: $0.x, y: row.y + CGFloat($0.lane) * 18, width: $0.width, height: 16).contains(point) }) {
            onSiteSelection?(label.site); draggingBases = false; return
        }
        if abs(point.y - row.baseY) < 6,
           let site = row.labels.first(where: { abs(x($0.site.topCut - row.range.lowerBound) - point.x) < 5 }) {
            onSiteSelection?(site.site); draggingBases = false; return
        }
        if let track = row.tracks.last(where: { trackRect($0, row: row).contains(point) }) {
            selectedFeature = track.id
            if let onFeatureGesture { onFeatureGesture(track.id, event.modifierFlags.contains(.shift)) } else { onFeatureSelection?(track.id) }
            if event.clickCount == 2 { onAction?(.editFeature(track.id)) }
            draggingBases = false; needsDisplay = true; return
        }
        if let onCodon, let track = row.tracks.last(where: { translations[$0.id] != nil && residueRect($0, row: row).contains(point) }),
           let codon = codon(featureID: track.id, at: index(at: point)), let positions = translations[track.id]?.codons[codon].positions {
            onCodon(track.id, positions); draggingBases = false; return
        }
        if let hit = lanes.hit(point, range: row.range, baseY: row.baseY, belowY: row.baseY + basesHeight, geometry: laneGeometry), let action = lanes.action(for: hit) {
            onAction?(.analysis(action)); draggingBases = false; return
        }
        if let marker = row.markers.first(where: { abs(x($0.bond - row.range.lowerBound) - point.x) < 6 && point.y >= row.baseY - 9 && point.y < row.baseY }) {
            if let onFeatureGesture { onFeatureGesture(marker.id, event.modifierFlags.contains(.shift)) } else { onFeatureSelection?(marker.id) }
            return
        }
        guard point.y >= row.baseY, point.y <= row.baseY + basesHeight else { return }
        draggingBases = true
        if let onBase { onBase(index(at: point), event.modifierFlags.contains(.shift)) }
        else {
            selectedFeature = nil; onFeatureSelection?(nil)
            if !event.modifierFlags.contains(.shift) { anchor = index(at: point) }
            let end = index(at: point); selected = min(anchor,end)..<(max(anchor,end)+1); onSelection?(selected)
        }
        needsDisplay = true
    }
    override func mouseDragged(with event: NSEvent) {
        if continueDirectDrag(event) { return }
        guard draggingBases, !rows.isEmpty else { return }
        let end = index(at: convert(event.locationInWindow, from: nil))
        if let onBase { onBase(end, true) }
        else { selected = min(anchor, end)..<(max(anchor, end) + 1); onSelection?(selected) }
        autoscroll(with: event); needsDisplay = true
    }
    override func keyDown(with event: NSEvent) {
        let shift = event.modifierFlags.contains(.shift)
        switch event.keyCode {
        case 36, 76: onSearchCommand?(shift ? -1 : 1)
        case 53: if !cancelDirectDrag() { onSearchCommand?(0) }
        case 123 where shift, 124 where shift: onAction?(.extendSelection(event.keyCode == 123 ? -1 : 1))
        case 125 where shift, 126 where shift: onAction?(.extendSelection(event.keyCode == 126 ? -columns : columns))
        case 115: if shift { onAction?(.extendSelectionToEnd(false)) } else { scroll(.zero) }
        case 119: if shift { onAction?(.extendSelectionToEnd(true)) } else { scroll(NSPoint(x: 0, y: max(0, frame.height - visibleRect.height))) }
        case 116: scroll(NSPoint(x: 0, y: max(0, visibleRect.minY - visibleRect.height + 40)))
        case 121: scroll(NSPoint(x: 0, y: min(max(0, frame.height - visibleRect.height), visibleRect.maxY - 40)))
        case 51, 117:
            if let selectedFeature { onAction?(.deleteFeature(selectedFeature)) } else { super.keyDown(with: event) }
        default: super.keyDown(with: event)
        }
    }
    private var magnification: CGFloat = 0
    override func magnify(with event: NSEvent) {
        magnification += event.magnification
        if abs(magnification) >= 0.06 || event.phase == .ended {
            onAction?(.zoom(options.zoom * Double(1 + magnification))); magnification = 0
        }
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        guard !rows.isEmpty, let onAction else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let canEditAnnotations = !recordInTrash
        let canEditRecord = canEditAnnotations && !ScratchTab.isScratchID(recordID)
        func add(_ title: String, enabled: Bool = true, _ action: @escaping () -> Void) {
            let item = ClosureMenuItem(title: title, handler: action); item.isEnabled = enabled; menu.addItem(item)
        }
        func featureItems(_ id: String) {
            guard let feature = featureByID[id] else { return }
            if selectedFeature != id { onFeatureGesture?(id, false); selectedFeature = id; needsDisplay = true }
            let name = "“\(feature.displayLabel)”"
            add("Edit \(name)…", enabled: canEditAnnotations) { onAction(.editFeature(id)) }
            add("Delete \(name)", enabled: canEditAnnotations) { onAction(.deleteFeature(id)) }
            menu.addItem(.separator())
            add("Copy Sequence") { onAction(.copyFeature(id, reverse: false)) }
            add("Copy Reverse Complement") { onAction(.copyFeature(id, reverse: true)) }
            if translations[id]?.derived != nil { add("Copy Translation") { onAction(.copyTranslation(id)) } }
            SelectionExportMenu.add(to: menu, SelectionCopyAvailability(feature: feature, length: bases.count, circular: circular), perform: onAction)
            FeaturePasteMenu.add(to: menu, in: window, perform: onAction)
            menu.addItem(.separator())
            add("Hide \(name)") { onAction(.hideFeature(id)) }
            add("Hide All \(feature.type) Features") { onAction(.hideType(feature.type)) }
        }
        let hasSelection = selection != nil || selected != nil
        switch target(at: convert(event.locationInWindow, from: nil)) {
        case .feature(let id, _), .residue(let id, _), .marker(let id): featureItems(id)
        case .lane(let hit): lanes.addMenuItems(hit, to: menu, allowsAnnotation: canEditRecord) { onAction(.analysis($0)) }
        case .site(let id):
            guard let site = sites.first(where: { $0.id == id }) else { return nil }
            add("Select \(site.enzyme.name) Recognition Site") { [weak self] in self?.onSiteSelection?(site) }
            add("Show \(site.enzyme.name) in Digests") { onAction(.showSiteInDigests(site)) }
        default:
            add("Copy", enabled: hasSelection) { onAction(.copySelection(reverse: false)) }
            add("Copy Reverse Complement", enabled: hasSelection) { onAction(.copySelection(reverse: true)) }
            SelectionExportMenu.add(to: menu, SelectionCopyAvailability(selection: selection, feature: { featureByID[$0] }, length: bases.count, circular: circular), perform: onAction)
            FeaturePasteMenu.add(to: menu, in: window, perform: onAction)
            menu.addItem(.separator())
            add("Annotate Selection…", enabled: canEditAnnotations && hasSelection) { onAction(.annotateSelection) }
            add("Find Enzymes in Selection", enabled: hasSelection) { onAction(.findEnzymesInSelection) }
            add("Use Selection for Find", enabled: hasSelection) { onAction(.useSelectionForFind) }
            menu.addItem(.separator()); add("Annotate from My Library…", enabled: canEditRecord) { onAction(.annotateFromLibrary) }
            // DNA operations.
            menu.addItem(.separator()); add("Edit DNA", enabled: canEditRecord) { onAction(.dnaOperation(.editDNA)) }
            if circular, case .base(let base) = target(at: convert(event.locationInWindow, from: nil)) {
                add("Set Origin at Base \((base + 1).formatted())…", enabled: canEditRecord) { onAction(.dnaOperation(.setOrigin(base))) }
            }
        }
        ImageExportMenu.addItems(to: menu, view: .sequence) { onAction(.image($0)) }
        return menu
    }
    @objc func copy(_ sender: Any?) {
        if let onCopy { onCopy(false); return }
        guard let selected else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(String(bytes: bases[selected], encoding: .utf8)!, forType: .string)
    }
    override func mouseUp(with event: NSEvent) { draggingBases = false; endDirectDrag() }
    @objc func copyReverseComplement(_ sender: Any?) { onCopy?(true) }
    @objc override func selectAll(_ sender: Any?) {
        guard !bases.isEmpty else { return }; selected = 0..<bases.count; onSelection?(selected); needsDisplay = true
    }
}

// MARK: Direct manipulation — geometry read by SelectionHandles.swift
extension NucleotideView {
    var directLength: Int { bases.count }
    var directCircular: Bool { circular }
    var directSelection: SequenceRegion? { selection?.region }
    var directSelectionIsFeature: Bool { if case .feature = selection?.source { return true }; return false }
    /// The selected feature, when it is drawn.
    var directFeature: SequenceFeature? { selectedFeature.flatMap { hiddenFeatures.contains($0) ? nil : featureByID[$0] } }
    var directBaseWidth: CGFloat { baseWidth }
    var directStrandsHeight: CGFloat { basesHeight }
    func directX(_ column: Int) -> CGFloat { x(column) }
    /// A bond's x and its row's strand top; `closing` places a region's exclusive end on
    /// the row of the base before it.
    func directBond(_ bond: Int, closing: Bool) -> (x: CGFloat, top: CGFloat, row: Int)? {
        guard !rows.isEmpty, bond >= 0, bond <= bases.count else { return nil }
        let index = min(rows.count - 1, max(0, (closing ? bond - 1 : bond) / columns))
        return (x(bond - rows[index].range.lowerBound), rows[index].baseY, index)
    }
    /// A feature's bar in a row, at the piece holding `base`.
    func directTrack(_ id: String, row index: Int, base: Int) -> CGRect? {
        guard rows.indices.contains(index) else { return nil }
        if directTrackFeatureID != id { directTrackFeatureID = id; directTracksByRow.removeAll(keepingCapacity: true) }
        let row = rows[index]
        if directTracksByRow[index] == nil {
            if directTracksByRow.count >= 4 { directTracksByRow.removeAll(keepingCapacity: true) }
            directTracksByRow[index] = row.tracks.filter { $0.id == id }
        }
        return directTracksByRow[index]?.first { $0.range.contains(base) }.map { trackRect($0, row: row) }
    }
    func directRow(at point: NSPoint) -> Int? { rows.isEmpty ? nil : rowIndex(point.y) }
    func directBase(at point: NSPoint) -> Int? { rows.isEmpty ? nil : index(at: point) }
    /// Row ranges and strand tops within a rect, for drag previews.
    func directRows(in rect: NSRect) -> [(range: Range<Int>, top: CGFloat)] {
        guard !rows.isEmpty else { return [] }
        return rows[rowIndex(rect.minY)...rowIndex(rect.maxY)].map { ($0.range, $0.baseY) }
    }
}

// MARK: ORF and translation lanes
extension NucleotideView {
    /// Applies ORF and reading-frame lanes. Rows get new heights only when lane counts or
    /// the ORF set change; a new selection or frame only repaints.
    func setAnalysisLanes(_ input: AnalysisLaneInput) {
        lanes.attach(recordID: recordID, checksum: sequenceChecksum, bases: bases)
        switch lanes.update(input, selection: selection) {
        case .none: break
        case .paint: needsDisplay = true
        case .layout:
            guard !rows.isEmpty else { return }
            let topBase = rows[rowIndex(visibleRect.minY)].range.lowerBound
            lanes.layout(columns: columns, length: bases.count)
            reflow(width: frame.width)
            reveal(topBase)
        }
    }
    private var laneGeometry: SequenceAnalysisLanes.Geometry {
        SequenceAnalysisLanes.Geometry(left: left, baseWidth: baseWidth, residueHeight: residueHeight, residueFont: residueFont, threeLetter: options.threeLetter)
    }
}

/// An NSMenuItem that runs a closure; used for context menus built per click.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("Not used") }
    @objc private func run() { handler() }
}

// MARK: Image export (ImageExport.swift)
extension NucleotideView: PagedExportCanvas {
    var exportRecordID: String { recordID }
    var exportRows: [CGRect] { rows.map { CGRect(x: 0, y: $0.y, width: bounds.width, height: $0.height) } }
    var exportSelectedRows: [Int] {
        var ranges = selection?.ranges ?? []
        if let selected { ranges.append(selected) }
        if let fragment = selectedFragment { ranges += fragment.wrapsOrigin ? [fragment.start..<bases.count, 0..<fragment.end] : [fragment.start..<max(fragment.start, fragment.end)] }
        guard columns > 0, !rows.isEmpty else { return [] }
        var result = Set<Int>()
        for range in ranges where !range.isEmpty { result.formUnion(min(rows.count - 1, range.lowerBound / columns)...min(rows.count - 1, (range.upperBound - 1) / columns)) }
        return result.sorted()
    }
    var exportLayoutToken: String { "\(recordID)|\(rows.count)|\(columns)|\(Int(bounds.width))|\(Int(rows.last.map { $0.y + $0.height } ?? 0))" }
    /// `draw(_:)` without background, hover card or drag handles; selection and Find
    /// highlights are dropped for the duration unless asked for. Nothing is invalidated.
    func drawExport(_ rect: CGRect, includeSelection: Bool) {
        let saved = (selection, selected, selectedFeature, selectedSite, selectedFragment, motifForward, motifReverse, hoverCard, directState.editing)
        if !includeSelection { selection = nil; selected = nil; selectedFeature = nil; selectedSite = nil; selectedFragment = nil; motifForward = []; motifReverse = [] }
        hoverCard = nil; directState.editing = DirectEditing(); paintsBackground = false
        defer {
            (selection, selected, selectedFeature, selectedSite, selectedFragment, motifForward, motifReverse, hoverCard, directState.editing) = saved
            paintsBackground = true
        }
        draw(rect)
    }
}
