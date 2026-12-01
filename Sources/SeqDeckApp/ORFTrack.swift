import AppKit
import SwiftUI
import SeqDeckCore

extension ViewSetting {
    static let showORFs = "showORFs"
    static let orfMinimum = "orfMinimumCodons"
    static let orfTable = "orfGeneticCode"
    static let frameTranslation = "frameTranslation"
    /// ORF and reading-frame keys, included in `all` so harnesses start from defaults.
    static let analysisKeys = [showORFs, orfMinimum, orfTable, frameTranslation]
}

/// ORF finder settings: display preferences, never repository data. Changing either one
/// finds ORFs again.
struct ORFSettings: Equatable {
    static let defaultMinimum = ORFFinder.defaultMinimum
    static let minimumPresets = [30, 50, 75, 100, 150, 300]
    static let minimumRange = 10...3000
    var minimum = ORFFinder.defaultMinimum
    /// NCBI genetic code 1 (ATG starts) or 11 (ATG, GTG and TTG starts).
    var table = 1
    init(minimum: Int = ORFFinder.defaultMinimum, table: Int = 1) {
        self.minimum = min(max(minimum, Self.minimumRange.lowerBound), Self.minimumRange.upperBound)
        self.table = table == 11 ? 11 : 1
    }
    static func tableName(_ table: Int) -> String {
        table == 11 ? "Bacterial and Plastid (11) · ATG, GTG, TTG" : "Standard (1) · ATG"
    }
    var summary: String { "≥\(minimum) aa · table \(table)" }
}

/// ORFs found on one record for one setting. Equality is by cache key and readiness, so
/// views compare results without walking thousands of ORFs.
struct ORFResult: Equatable {
    let key: String
    let settings: ORFSettings
    var orfs: [OpenReadingFrame] = []
    var ready = false
    /// Indices into `orfs` per frame lane (+1 … −3), each sorted by start, for map hit testing.
    var byFrame: [[Int]] = Array(repeating: [], count: 6)
    /// Per lane: ORFs that cross a circular origin, and the longest span (bounds the backward scan).
    var wrapping: [[Int]] = Array(repeating: [], count: 6)
    var longestInFrame: [Int] = Array(repeating: 0, count: 6)
    /// Map arrow paths, rebuilt only when this result or the map geometry changes.
    let mapCache = ORFMapCache()
    static func == (a: ORFResult, b: ORFResult) -> Bool { a.key == b.key && a.ready == b.ready }
    /// Record checksum, topology and settings; the dictionary holding results is keyed by record ID.
    static func key(_ record: DNARecord, _ settings: ORFSettings) -> String {
        record.sha256 + ":" + record.topology.rawValue + ":\(settings.minimum):\(settings.table)"
    }
    static func lane(_ orf: OpenReadingFrame) -> Int { (orf.reverse ? 3 : 0) + orf.frame - 1 }
    /// A pending result has no ORFs; a finished one indexes them by frame lane.
    init(key: String, settings: ORFSettings, orfs: [OpenReadingFrame]? = nil, length: Int = 0) {
        self.key = key; self.settings = settings
        guard let orfs else { return }
        self.orfs = orfs; ready = true
        for (index, orf) in orfs.enumerated() {
            let lane = Self.lane(orf)
            byFrame[lane].append(index); longestInFrame[lane] = max(longestInFrame[lane], orf.count)
            if orf.start + orf.count > length { wrapping[lane].append(index) }
        }
    }
    /// ORFs in one frame lane that share a base with `window` (zero-based, inclusive).
    func orfs(lane: Int, overlapping window: ClosedRange<Int>, length: Int) -> [OpenReadingFrame] {
        let indices = byFrame[lane]
        var low = 0, high = indices.count
        while low < high { let mid = (low + high) / 2; if orfs[indices[mid]].start <= window.upperBound { low = mid + 1 } else { high = mid } }
        var result = [OpenReadingFrame]()
        var i = low - 1
        while i >= 0, orfs[indices[i]].start + longestInFrame[lane] > window.lowerBound {
            let orf = orfs[indices[i]]
            if orf.start + orf.count > window.lowerBound { result.append(orf) }
            i -= 1
        }
        // A piece past a circular origin begins at base 0.
        for index in wrapping[lane] where orfs[index].start + orfs[index].count - length > window.lowerBound { result.append(orfs[index]) }
        return result
    }
}

/// Main-thread geometry cache for map ORF arrows.
final class ORFMapCache {
    var key = ""
    var lanes: [Path] = []
    var heads: [Path] = []
    var labels: [(text: String, at: CGPoint, lane: Int)] = []
    var hovering = false
}

enum ORFStyle {
    /// Frame hues: forward frames cool, reverse frames warm, so the strand reads at a glance.
    private static let rgb: [(Double, Double, Double)] = [
        (0.18, 0.60, 0.42), (0.13, 0.53, 0.70), (0.36, 0.44, 0.82),
        (0.86, 0.47, 0.18), (0.82, 0.30, 0.44), (0.60, 0.38, 0.74)
    ]
    private static let light = rgb.map { NSColor(srgbRed: $0.0, green: $0.1, blue: $0.2, alpha: 1) }
    private static let dark = light.map { $0.blended(withFraction: 0.18, of: .white) ?? $0 }
    private static let lightEdges = light.map { $0.blended(withFraction: 0.35, of: .black) ?? $0 }
    private static let darkEdges = dark.map { $0.blended(withFraction: 0.35, of: .black) ?? $0 }
    private static let lightInks = light.map { VisualizationStyle.labelColor(on: $0) }, darkInks = dark.map { VisualizationStyle.labelColor(on: $0) }
    /// Indexed by `ORFResult.lane`: +1, +2, +3, −1, −2, −3.
    static func colors(dark isDark: Bool) -> [NSColor] { isDark ? dark : light }
    static func edges(dark isDark: Bool) -> [NSColor] { isDark ? darkEdges : lightEdges }
    static func inks(dark isDark: Bool) -> [NSColor] { isDark ? darkInks : lightInks }
    static func describe(_ orf: OpenReadingFrame, length: Int) -> (status: String, card: [String]) {
        let bounds = orf.displayBounds(length: length)
        let span = "\(bounds.first.formatted())–\(bounds.last.formatted())"
        let frame = orf.readingFrame.label
        return ("ORF \(frame) · \(orf.aminoAcids.formatted()) aa · \(orf.count.formatted()) bp · \(span)",
                ["ORF \(orf.aminoAcids.formatted()) aa · frame \(frame)",
                 "\(orf.count.formatted()) bp including stop · \(orf.reverse ? "reverse" : "forward") strand",
                 "Bases \(span)" + (bounds.first > bounds.last ? " · across the origin" : ""),
                 "Click to select · right-click to annotate"])
    }
}

/// ORF and translation gestures the model performs. Selecting and copying never change data;
/// annotation goes through `Repository.commitAnnotations`.
enum AnalysisAction {
    case selectORF(OpenReadingFrame, reveal: Bool)
    case copyProtein(OpenReadingFrame), copyDNA(OpenReadingFrame), annotateORF(OpenReadingFrame)
    case selectCodon([Int], reverse: Bool)
    case copySelectionTranslation(reverse: Bool)

    /// Context-menu items shared by the sequence canvas, maps and ORF list.
    static func addORFItems(_ orf: OpenReadingFrame, to menu: NSMenu, allowsAnnotation: Bool, perform: @escaping (AnalysisAction) -> Void) {
        func add(_ title: String, _ action: AnalysisAction) { menu.addItem(ClosureMenuItem(title: title) { perform(action) }) }
        add("Select ORF", .selectORF(orf, reveal: false))
        menu.addItem(.separator())
        add("Copy Protein", .copyProtein(orf))
        add("Copy DNA", .copyDNA(orf))
        if allowsAnnotation {
            menu.addItem(.separator())
            add("Annotate ORF as CDS…", .annotateORF(orf))
        }
    }
}

struct ORFAnnotationRequest: Identifiable {
    let id = UUID()
    let recordID: String
    let recordName: String
    let checksum: String
    let topology: Topology
    let length: Int
    let orf: OpenReadingFrame
    let table: Int
    let location: String
    /// Label of an existing CDS with exactly this location, if any.
    let duplicate: String?
}

extension AppModel {
    /// Finds ORFs off the main thread, once per record checksum, topology and settings.
    func requestORFs(_ record: DNARecord, settings: ORFSettings) {
        let id = record.id, key = ORFResult.key(record, settings)
        if orfResults[id]?.key == key { return }
        orfTasks[id]?.cancel()
        orfResults[id] = ORFResult(key: key, settings: settings)
        let circular = record.topology == .circular
        orfTasks[id] = Task.detached(priority: .userInitiated) { [weak self] in
            guard let orfs = try? ORFFinder.find(Array(record.bases.utf8), circular: circular, minimumCodons: settings.minimum, table: settings.table),
                  !Task.isCancelled else { return }
            let result = ORFResult(key: key, settings: settings, orfs: orfs, length: record.summary.length)
            await MainActor.run { [weak self] in
                guard !Task.isCancelled, let self, self.orfResults[id]?.key == key else { return }
                self.orfTasks[id] = nil
                self.orfResults[id] = result
            }
        }
    }
    func discardORFs(_ id: String? = nil) {
        if let id { orfTasks[id]?.cancel(); orfTasks[id] = nil; orfResults[id] = nil; return }
        for task in orfTasks.values { task.cancel() }
        orfTasks = [:]; orfResults = [:]; orfAnnotation = nil
    }

    func performAnalysis(_ action: AnalysisAction) {
        guard let record = active else { return }
        let n = record.summary.length, circular = record.topology == .circular
        func copy(_ text: String, _ note: String) {
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string); message = note
        }
        switch action {
        case .selectORF(let orf, let reveal):
            guard let region = SequenceRegion(start: orf.start, count: orf.count, length: n, circular: circular) else { return }
            chooseSequence(SequenceSelection(region: region), reveal: reveal)
        case .copyProtein(let orf):
            copy(orf.protein, "Copied ORF protein · \(orf.aminoAcids.formatted()) residues, without the stop")
        case .copyDNA(let orf):
            copy(String(decoding: orf.codingBases(sequenceBytes), as: UTF8.self), "Copied ORF DNA · \(orf.count.formatted()) bp, start through stop, 5′→3′ on its strand")
        case .annotateORF(let orf): promptORFAnnotation(orf)
        case .selectCodon(let positions, let reverse):
            if let codon = SequenceSelection(codon: positions, reverse: reverse, length: n, circular: circular) { chooseSequence(codon) }
        case .copySelectionTranslation(let reverse):
            guard let selection = sequenceSelection, let reading = SelectionTranslation(selection, reverse: reverse) else { NSSound.beep(); return }
            let bytes = sequenceBytes
            let protein = String((0..<reading.codonCount).compactMap { reading.codon($0, dna: bytes)?.residue })
            copy(protein, "Copied selection translation · \(protein.count.formatted()) residues, \(reverse ? "reverse" : "forward") strand")
        }
    }

    func promptORFAnnotation(_ orf: OpenReadingFrame) {
        guard let record = active else { return }
        guard record.summary.deletedAt == nil else { message = "Restore this sequence from the Trash before annotating it."; NSSound.beep(); return }
        guard !isScratchTab(record.id) else { message = "Save this scratch tab before annotating it."; NSSound.beep(); return }
        guard dnaDraft == nil else { message = "Save or discard the DNA draft before annotating an ORF."; return }
        guard canMutate, annotationEditor == nil else { message = "The library is busy. Try again in a moment."; NSSound.beep(); return }
        let n = record.summary.length
        guard let location = try? orf.location(length: n, topology: record.topology) else { NSSound.beep(); return }
        pinActiveTab()
        let pieces = orf.pieces(length: n)
        let duplicate = record.features.first { feature in
            guard feature.type == "CDS" else { return false }
            var spans = feature.location.segments.filter { $0.strand == (orf.reverse ? .reverse : .forward) }.map(\.range)
            if orf.reverse { spans.reverse() }
            return spans == pieces && feature.location.segments.count == spans.count
        }?.displayLabel
        orfAnnotation = ORFAnnotationRequest(recordID: record.id, recordName: record.summary.name, checksum: record.sha256, topology: record.topology, length: n,
                                             orf: orf, table: orfResults[record.id]?.settings.table ?? ORFSettings().table, location: location, duplicate: duplicate)
    }

    /// Adds one CDS for the ORF as a single version and Undo step ("Annotate ORF").
    func annotateORF(_ request: ORFAnnotationRequest, label: String) async throws {
        guard canMutate, let repository else { throw SeqDeckError.message("The library is busy. Try again in a moment.") }
        busy = true; defer { busy = false }
        let baseline = try await repository.annotationSnapshot(recordID: request.recordID)
        guard baseline.record.sha256 == request.checksum, baseline.record.topology == request.topology, baseline.record.summary.deletedAt == nil else {
            throw SeqDeckError.message("This sequence changed after its ORFs were found. Close this sheet and try again.")
        }
        let feature = try ORFAnnotation.feature(request.orf, label: label, table: request.table, length: baseline.record.summary.length, topology: baseline.record.topology)
        try await repository.commitAnnotations(baseline: baseline, features: baseline.record.features + [feature], name: ORFAnnotation.undoName)
        try await annotationsChanged(recordID: request.recordID, selectedID: feature.id)
        message = "Annotated “\(feature.label)” as CDS · Undo available"
    }
}

/// Confirms "Annotate ORF as CDS…" with an editable name.
struct ORFAnnotationSheet: View {
    @ObservedObject var model: AppModel
    let request: ORFAnnotationRequest
    @State private var label = ""
    @State private var formError: String?
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss
    private var name: String { label.trimmingCharacters(in: .whitespacesAndNewlines) }
    var body: some View {
        let orf = request.orf, bounds = orf.displayBounds(length: request.length)
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("Annotate ORF as CDS").font(.headline); Spacer(); Text(request.recordName).foregroundStyle(.secondary).lineLimit(1) }
            Form {
                TextField("Name", text: $label)
                LabeledContent("Location") { Text(request.location).font(.system(.body, design: .monospaced)).textSelection(.enabled) }
                LabeledContent("Reading frame") {
                    Text("\(orf.readingFrame.label) · \(orf.aminoAcids.formatted()) aa · \(orf.count.formatted()) bp including stop · bases \(bounds.first.formatted())–\(bounds.last.formatted())")
                }
                LabeledContent("Genetic code") { Text(ORFSettings.tableName(request.table)) }
            }.textFieldStyle(.roundedBorder)
            Text("Adds one CDS with /codon_start=1 and /transl_table=\(request.table). SeqDeck derives its /translation from the stored DNA; the DNA is not changed. Undo removes it in one step.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let duplicate = request.duplicate {
                Label("“\(duplicate)” is already a CDS at this location.", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            if let formError { Text(formError).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Annotate") { save() }.keyboardShortcut(.defaultAction).disabled(saving || name.isEmpty)
            }
        }.padding(18).frame(width: 500).onAppear { label = ORFAnnotation.defaultLabel(request.orf) }
    }
    private func save() {
        saving = true
        Task {
            do { try await model.annotateORF(request, label: name); dismiss() }
            catch { formError = error.localizedDescription; saving = false }
        }
    }
}

/// Toolbar count of ORFs for the current settings; opens a sortable list.
struct ORFToolbarButton: View {
    @ObservedObject var model: AppModel
    let record: DNARecord
    let compact: Bool
    var body: some View {
        let result = model.orfResults[record.id]
        let count = result?.ready == true ? result!.orfs.count.formatted() : "…"
        // The list popover is attached once, to the toolbar row, because the toolbar is
        // measured in both its full and compact forms.
        Button { model.orfListVisible.toggle() } label: {
            Label(compact ? count : "\(count) ORFs", systemImage: "arrow.right.to.line").labelStyle(.titleAndIcon)
        }
        .controlSize(.small)
        .help(result?.ready == true ? "ORFs \(result!.settings.summary). Click for a list." : "Finding ORFs…")
    }
}

/// Every ORF for the current settings; selecting a row selects and reveals the ORF.
struct ORFListView: View {
    enum Order: String, CaseIterable, Identifiable { case length = "Longest First", position = "By Position"; var id: String { rawValue } }
    @ObservedObject var model: AppModel
    let record: DNARecord
    @State private var order = Order.length
    @State private var chosen: String?
    var body: some View {
        let result = model.orfResults[record.id], n = record.summary.length
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Open Reading Frames").font(.headline)
                Spacer()
                Picker("Order", selection: $order) { ForEach(Order.allCases) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.small)
            }
            if let result, result.ready {
                Text("\(result.orfs.count.formatted()) found · \(result.settings.summary) · both strands").font(.caption).foregroundStyle(.secondary)
                if result.orfs.isEmpty {
                    Text("No ORFs of at least \(result.settings.minimum) amino acids. Lower the minimum in View › ORF Options or Settings › Sequence.")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(order == .length ? result.orfs.sorted { ($0.count, -$0.start) > ($1.count, -$1.start) } : result.orfs, selection: $chosen) { orf in
                        let bounds = orf.displayBounds(length: n)
                        HStack {
                            Circle().fill(Color(nsColor: ORFStyle.colors(dark: false)[ORFResult.lane(orf)])).frame(width: 8, height: 8)
                            Text("ORF \(orf.aminoAcids.formatted()) aa").fontWeight(.medium)
                            Spacer()
                            Text("\(orf.readingFrame.label) · \(bounds.first.formatted())–\(bounds.last.formatted())").font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                        }.tag(orf.id)
                        .contextMenu {
                            Button("Select ORF") { model.performAnalysis(.selectORF(orf, reveal: true)) }
                            Divider()
                            Button("Copy Protein") { model.performAnalysis(.copyProtein(orf)) }
                            Button("Copy DNA") { model.performAnalysis(.copyDNA(orf)) }
                            Divider()
                            Button("Annotate ORF as CDS…") { model.orfListVisible = false; model.performAnalysis(.annotateORF(orf)) }
                                .disabled(!model.canMutate || model.isScratchTab(record.id) || record.summary.deletedAt != nil || model.dnaDraft != nil)
                        }
                    }
                    .onChange(of: chosen) { _, id in
                        guard let id, model.activeID == record.id, let orf = result.orfs.first(where: { $0.id == id }) else { return }
                        model.performAnalysis(.selectORF(orf, reveal: true))
                    }
                }
            } else {
                ProgressView("Finding ORFs…").controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Text("Select a row to select the ORF · right-click to copy or annotate").font(.caption).foregroundStyle(.tertiary)
        }.padding(12).frame(width: 400, height: 440)
    }
}

/// ORF arrows on the Linear Map (a band of six frame lanes) and the Plasmid Map (six
/// rings inside the features). Paths are cached per result and geometry.
struct ORFMapTrack {
    let result: ORFResult
    let length: Int
    let hover: HoverState?
    static let laneHeight: CGFloat = 10, laneStep: CGFloat = 13
    /// Height reserved below the Linear Map's other tracks, including its caption.
    static let linearReserve: CGFloat = 6 * laneStep + 44
    /// Six rings inside the innermost feature ring; nil when the center is too crowded.
    static func ring(inside innerRadius: CGFloat) -> ORFRing? {
        let outer = innerRadius - 6, step = min(7, (outer - 24) / 6)
        return step >= 2.5 ? ORFRing(outer: outer, step: step) : nil
    }
    func linearBand(below top: CGFloat, x0: CGFloat, x1: CGFloat) -> CGRect {
        CGRect(x: x0, y: top + 22, width: x1 - x0, height: 6 * Self.laneStep)
    }

    func draw(_ context: inout GraphicsContext, band: CGRect?, ring: ORFRing?, center: CGPoint, dark: Bool) {
        let colors = ORFStyle.colors(dark: dark), inks = ORFStyle.inks(dark: dark)
        if let band {
            let caption = result.ready ? "ORFs \(result.settings.summary) · \(result.orfs.count.formatted()) found" : "Finding ORFs…"
            context.draw(Text(caption).font(.system(size: 9)).foregroundStyle(.secondary), at: CGPoint(x: band.minX, y: band.minY - 9), anchor: .leading)
            for lane in 0..<6 {
                let y = band.minY + CGFloat(lane) * Self.laneStep + Self.laneHeight / 2
                context.draw(Text(ReadingFrame.all[lane].label).font(.system(size: 8, design: .monospaced)).foregroundStyle(.secondary), at: CGPoint(x: band.minX - 4, y: y), anchor: .trailing)
                context.stroke(Path { $0.move(to: CGPoint(x: band.minX, y: y)); $0.addLine(to: CGPoint(x: band.maxX, y: y)) }, with: .color(.secondary.opacity(0.18)), lineWidth: 0.5)
            }
        }
        guard result.ready, band != nil || ring != nil else { return }
        let cache = paths(band: band, ring: ring, center: center)
        for lane in 0..<6 {
            let color = Color(nsColor: colors[lane])
            if band != nil { context.fill(cache.lanes[lane], with: .color(color)) }
            else if let ring { context.stroke(cache.lanes[lane], with: .color(color), style: StrokeStyle(lineWidth: ring.step * 0.7, lineCap: .butt)) }
            context.fill(cache.heads[lane], with: .color(color))
        }
        for label in cache.labels {
            context.draw(Text(label.text).font(.system(size: 8, weight: .semibold)).foregroundStyle(Color(nsColor: inks[label.lane])), at: label.at)
        }
    }

    private func paths(band: CGRect?, ring: ORFRing?, center: CGPoint) -> ORFMapCache {
        let cache = result.mapCache
        let key = "\(result.key)|\(String(describing: band))|\(String(describing: ring))|\(center)"
        guard cache.key != key else { return cache }
        var lanes = Array(repeating: Path(), count: 6), heads = Array(repeating: Path(), count: 6)
        var labels = [(text: String, at: CGPoint, lane: Int)](), candidates = [(count: Int, label: (text: String, at: CGPoint, lane: Int))]()
        let n = CGFloat(max(1, length))
        if let band {
            let scale = band.width / n
            for orf in result.orfs {
                let lane = ORFResult.lane(orf), y = band.minY + CGFloat(lane) * Self.laneStep
                let pieces = orf.pieces(length: length)
                for (index, piece) in pieces.enumerated() {
                    let rect = CGRect(x: band.minX + CGFloat(piece.lowerBound) * scale, y: y, width: max(1.5, CGFloat(piece.count) * scale), height: Self.laneHeight)
                    // The 3′ end: the last piece's end going forward, the first piece's start in reverse.
                    let head = orf.reverse ? index == 0 : index == pieces.count - 1
                    if head && rect.width >= 7 {
                        let size = min(6, rect.width / 2)
                        lanes[lane].addRect(orf.reverse ? rect.divided(atDistance: size, from: .minXEdge).remainder : rect.divided(atDistance: size, from: .maxXEdge).remainder)
                        let tipX = orf.reverse ? rect.minX : rect.maxX, baseX = orf.reverse ? rect.minX + size : rect.maxX - size
                        heads[lane].move(to: CGPoint(x: baseX, y: rect.minY)); heads[lane].addLine(to: CGPoint(x: tipX, y: rect.midY))
                        heads[lane].addLine(to: CGPoint(x: baseX, y: rect.maxY)); heads[lane].closeSubpath()
                    } else { lanes[lane].addRect(rect) }
                }
                // Label only arrows long enough for their text, longest first, at a bounded count.
                if let widest = pieces.max(by: { $0.count < $1.count }), CGFloat(widest.count) * scale >= 64 {
                    candidates.append((orf.count, ("\(orf.aminoAcids) aa", CGPoint(x: band.minX + (CGFloat(widest.lowerBound) + CGFloat(widest.count) / 2) * scale, y: y + Self.laneHeight / 2), lane)))
                }
            }
            labels = candidates.sorted { $0.count > $1.count }.prefix(240).map(\.label)
        } else if let ring {
            for orf in result.orfs {
                let lane = ORFResult.lane(orf), radius = ring.radius(lane)
                let a = Double(orf.start) / Double(n) * 2 * .pi, b = Double(orf.start + orf.count) / Double(n) * 2 * .pi
                let steps = max(1, Int((b - a) * Double(radius) / 3))
                for i in 0...steps {
                    let p = point(a + (b - a) * Double(i) / Double(steps), radius: radius, center: center)
                    if i == 0 { lanes[lane].move(to: p) } else { lanes[lane].addLine(to: p) }
                }
                if (b - a) * Double(radius) >= 8 {
                    let size = Double(ring.step * 0.9), tip = orf.reverse ? a : b, back = orf.reverse ? a + 5 / Double(radius) : b - 5 / Double(radius)
                    heads[lane].move(to: point(back, radius: radius + CGFloat(size) / 2 + 1, center: center))
                    heads[lane].addLine(to: point(tip, radius: radius, center: center))
                    heads[lane].addLine(to: point(back, radius: radius - CGFloat(size) / 2 - 1, center: center)); heads[lane].closeSubpath()
                }
            }
        }
        cache.key = key; cache.lanes = lanes; cache.heads = heads; cache.labels = labels
        return cache
    }
    private func point(_ angle: Double, radius: CGFloat, center: CGPoint) -> CGPoint {
        CGPoint(x: center.x + CGFloat(sin(angle)) * radius, y: center.y - CGFloat(cos(angle)) * radius)
    }

    /// The ORF under a point, allowing a few points of slack for arrows narrower than a pixel.
    func hit(_ p: CGPoint, band: CGRect?, ring: ORFRing?, center: CGPoint) -> OpenReadingFrame? {
        guard result.ready, length > 0 else { return nil }
        let lane: Int, coordinate: Int, slack: Int
        if let band {
            guard band.insetBy(dx: -3, dy: -2).contains(p) else { return nil }
            lane = min(5, max(0, Int((p.y - band.minY) / Self.laneStep)))
            let y = band.minY + CGFloat(lane) * Self.laneStep
            guard p.y >= y - 2, p.y <= y + Self.laneHeight + 2 else { return nil }
            let scale = band.width / CGFloat(length)
            coordinate = Int((p.x - band.minX) / scale); slack = Int(3 / scale)
        } else if let ring {
            let distance = hypot(p.x - center.x, p.y - center.y)
            guard let index = ring.lane(at: distance) else { return nil }
            lane = index
            var angle = atan2(p.x - center.x, center.y - p.y); if angle < 0 { angle += 2 * .pi }
            coordinate = Int(angle / (2 * .pi) * Double(length)); slack = Int(3 / (2 * .pi * distance) * Double(length))
        } else { return nil }
        let window = (coordinate - slack)...(coordinate + slack)
        return result.orfs(lane: lane, overlapping: window, length: length).min { a, b in
            func gap(_ orf: OpenReadingFrame) -> Int { orf.start <= coordinate && coordinate < orf.start + orf.count ? 0 : min(abs(orf.start - coordinate), abs(orf.start + orf.count - coordinate)) }
            return gap(a) < gap(b)
        }
    }
    /// Status-line readout while the pointer is over an ORF.
    @MainActor func hover(_ orf: OpenReadingFrame?) {
        let cache = result.mapCache
        if let orf { hover?.set(ORFStyle.describe(orf, length: length).status); cache.hovering = true }
        else if cache.hovering { hover?.set(nil); cache.hovering = false }
    }
}

/// Plasmid Map ORF rings: lane 0 (+1) outermost.
struct ORFRing: Equatable, CustomStringConvertible {
    let outer: CGFloat
    let step: CGFloat
    var inner: CGFloat { outer - 6 * step }
    func radius(_ lane: Int) -> CGFloat { outer - (CGFloat(lane) + 0.5) * step }
    func lane(at distance: CGFloat) -> Int? {
        guard distance <= outer + 2, distance >= inner - 2 else { return nil }
        return min(5, max(0, Int((outer - distance) / step)))
    }
    var description: String { "\(outer)/\(step)" }
}

extension MoleculeMapView {
    /// Shows ORFs for this record, or none when `result` is nil.
    func orfTrack(_ result: ORFResult?, length: Int, hover: HoverState?) -> MoleculeMapView {
        var copy = self
        copy.orfTrack = result.map { ORFMapTrack(result: $0, length: length, hover: hover) }
        return copy
    }
}
