import SwiftUI
import SeqDeckCore

// MARK: - Session state

/// One sample lane: a virtual digest of the tab's record with these enzymes (none = uncut).
/// Lanes are session state of one tab and are never saved.
struct GelLaneSpec: Identifiable, Hashable {
    let id = UUID()
    /// Catalog order, as Run Digest uses.
    var enzymes: [String]
    /// Empty means the enzyme names.
    var customLabel = ""
    var defaultLabel: String { enzymes.isEmpty ? "Uncut" : enzymes.joined(separator: " + ") }
    var label: String {
        let trimmed = customLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? defaultLabel : trimmed
    }
    static func catalogOrder(_ names: Set<String>) -> [String] { RestrictionCatalog.enzymes.map(\.name).filter(names.contains) }
}

/// Fragments listed below the gel: a band and any band drawn on top of it in the same lane.
struct GelPin: Equatable {
    let lane: String
    let bands: [Int]
}

/// A tab's virtual gel lanes and listed band; session only.
struct GelSession {
    static let defaultLadder = "N3200" // NEB 1 kb Plus
    var lanes: [GelLaneSpec] = []
    /// True while the only lane is the automatically added current digest; it then follows Run Digest.
    var followsDigest = false
    var pinned: GelPin?
}

extension AppModel {
    var gelSession: GelSession {
        get { inspection.gel }
        set { updateInspection { $0.gel = newValue } }
    }
    var gelLadders: [DNALadder] {
        let chosen = gelLadderIDs.compactMap(LadderCatalog.ladder(id:))
        return chosen.isEmpty ? LadderCatalog.ladders.filter { $0.id == GelSession.defaultLadder } : chosen
    }
    /// Enzymes of the digest last run in this tab.
    var currentDigestEnzymes: [String]? { digestResult.map { $0.enzymes.map(\.name) } }
    var currentDigestOnGel: Bool { currentDigestEnzymes.map { names in gelSession.lanes.contains { $0.enzymes == names } } ?? false }
    /// A digest of the active record from its cached sites; nil until site analysis finishes.
    func gelDigest(_ enzymes: [String]) -> DigestResult? {
        guard let record = active, record.summary.length > 0, !activeRestrictionResults.isEmpty else { return nil }
        let names = Set(enzymes)
        let chosen = RestrictionCatalog.enzymes.filter { names.contains($0.name) }
        return VirtualDigest.run(length: record.summary.length, topology: record.topology,
                                 sites: chosen.flatMap { activeRestrictionResults[$0.name] ?? [] }, enzymes: chosen)
    }
    /// The first gel shows the current digest; an untouched automatic lane follows later digests.
    func seedGelLanes() {
        guard let enzymes = currentDigestEnzymes else { return }
        let session = gelSession
        guard session.lanes.isEmpty || (session.followsDigest && session.lanes.map(\.enzymes) != [enzymes]) else { return }
        updateInspection { $0.gel.lanes = [GelLaneSpec(enzymes: enzymes)]; $0.gel.followsDigest = true; $0.gel.pinned = nil }
    }
    func editGelLanes(_ mutate: (inout [GelLaneSpec]) -> Void) {
        updateInspection { state in
            mutate(&state.gel.lanes)
            state.gel.lanes = Array(state.gel.lanes.prefix(VirtualGel.maximumSampleLanes))
            state.gel.followsDigest = false; state.gel.pinned = nil
        }
    }
    func addGelLane(_ enzymes: [String]) {
        guard gelSession.lanes.count < VirtualGel.maximumSampleLanes else { return }
        editGelLanes { $0.append(GelLaneSpec(enzymes: enzymes)) }
    }
    func addCurrentDigestAsGelLane() {
        guard let enzymes = currentDigestEnzymes, !currentDigestOnGel else { return }
        addGelLane(enzymes)
    }
    func renameGelLane(_ id: UUID, to label: String) {
        updateInspection { state in
            guard let index = state.gel.lanes.firstIndex(where: { $0.id == id }) else { return }
            state.gel.lanes[index].customLabel = label; state.gel.followsDigest = false
        }
    }
    func moveGelLane(_ id: UUID, by offset: Int) {
        editGelLanes { lanes in
            guard let index = lanes.firstIndex(where: { $0.id == id }), lanes.indices.contains(index + offset) else { return }
            lanes.swapAt(index, index + offset)
        }
    }
    /// Everything the gel drawing needs for the active tab; nil while sites are being analyzed.
    /// Image export can render `VirtualGelFigureView(figure:)` from this off-screen.
    func virtualGelFigure() -> GelFigure? {
        guard let record = active else { return nil }
        var samples: [(GelLaneSpec, DigestResult)] = []
        for spec in gelSession.lanes {
            guard let digest = gelDigest(spec.enzymes) else { return nil }
            samples.append((spec, digest))
        }
        return GelFigure(record: record, ladders: gelLadders, samples: samples)
    }
}

// MARK: - Figure

/// A virtual gel's lanes and bands: one ladder on the left, up to three samples, an optional
/// second ladder on the right. A pure value, so the drawing can be repeated off-screen.
struct GelFigure {
    enum Content {
        case ladder(DNALadder)
        case sample(GelLaneSpec, DigestResult)
    }
    struct Lane: Identifiable {
        /// "ladder-left"/"ladder-right" or the sample lane's UUID.
        let id: String
        let content: Content
        let lane: GelLane
        var ladder: DNALadder? { if case .ladder(let ladder) = content { return ladder }; return nil }
        var sample: (spec: GelLaneSpec, digest: DigestResult)? { if case .sample(let spec, let digest) = content { return (spec, digest) }; return nil }
        var caption: String { ladder?.shortName ?? lane.label }
    }
    /// Changes whenever anything drawn changes; the record checksum covers its sites.
    let key: String
    let recordID: String
    let recordName: String
    let gel: VirtualGel
    let lanes: [Lane]
    /// Heaviest sample band, so sample brightness compares across lanes of the one record.
    let sampleMassMaximum: Double
    var hasUncutCircle: Bool { lanes.contains { $0.sample?.digest.isUncutCircle == true } }
    var sampleCount: Int { lanes.filter { $0.sample != nil }.count }
    /// A comfortable export width for this many lanes.
    var idealWidth: Double { 2 * GelLayout.sideLabels + Double(lanes.count) * 92 + Double(lanes.count + 1) * 20 }

    init?(record: DNARecord, ladders: [DNALadder], samples: [(GelLaneSpec, DigestResult)]) {
        var contents = [(String, Content)]()
        if let first = ladders.first { contents.append(("ladder-left", .ladder(first))) }
        contents += samples.map { ($0.0.id.uuidString, .sample($0.0, $0.1)) }
        if ladders.count > 1 { contents.append(("ladder-right", .ladder(ladders[1]))) }
        let lanes = contents.map { _, content -> GelLaneContent in
            switch content {
            case .ladder(let ladder): return .ladder(ladder)
            case .sample(let spec, let digest): return .sample(GelSample(recordID: record.id, digest: digest, label: spec.label))
            }
        }
        guard let gel = try? VirtualGel(lanes: lanes) else { return nil }
        self.gel = gel
        self.lanes = zip(contents, gel.lanes).map { Lane(id: $0.0, content: $0.1, lane: $1) }
        recordID = record.id
        recordName = record.summary.name
        sampleMassMaximum = self.lanes.filter { $0.sample != nil }.flatMap(\.lane.bands).compactMap(\.relativeMass).max() ?? 0
        key = ([record.id, record.sha256, record.topology.rawValue] + contents.map { id, content in
            switch content {
            case .ladder(let ladder): return id + "=" + ladder.id
            case .sample(let spec, _): return id + "=" + spec.enzymes.joined(separator: ",") + "|" + spec.label
            }
        }).joined(separator: "\u{1F}")
    }
    func brightness(lane: Int, band: GelBand) -> Double {
        let maximum = lanes[lane].ladder == nil ? sampleMassMaximum : lanes[lane].lane.bands.compactMap(\.relativeMass).max() ?? 0
        let value = GelPresentation.brightness(mass: band.relativeMass, maximum: maximum)
        return band.reference ? max(value, 0.95) : value
    }
}

enum GelHit: Equatable {
    case band(lane: Int, band: Int)
    case header(lane: Int)
}

/// Lane and band geometry shared by drawing and hit-testing.
struct GelLayout {
    static let header = 40.0, sideLabels = 58.0, sideMargin = 16.0, bottomMargin = 12.0, footerNote = 26.0
    static let wellDepth = 7.0, maximumLaneWidth = 92.0
    let size: CGSize
    let panel: CGRect
    let slab: CGRect
    let laneWidth: Double
    let gap: Double

    init(size: CGSize, figure: GelFigure) {
        self.size = size
        let count = Double(max(1, figure.lanes.count))
        let left = figure.lanes.first?.ladder != nil ? Self.sideLabels : Self.sideMargin
        let right = figure.lanes.count > 1 && figure.lanes.last?.ladder != nil ? Self.sideLabels : Self.sideMargin + 6
        // Lanes up to 92 pt with gaps of about a fifth of a lane; narrow views shrink both.
        var lane = max(22, min(Self.maximumLaneWidth, (size.width - left - right) / (count * 1.22 + 0.22)))
        var gap = max(6, lane * 0.22)
        // Too narrow for that minimum: tighten the gaps, then the lanes, so the outer ladder's
        // labels stay inside the view rather than being cut off.
        if count * lane + (count + 1) * gap + left + right > size.width {
            gap = max(3, (size.width - left - right - count * lane) / (count + 1))
            lane = max(16, (size.width - left - right - (count + 1) * gap) / count)
        }
        let width = count * lane + (count + 1) * gap
        let x = max(0, (size.width - left - width - right) / 2)
        let footer = figure.hasUncutCircle ? Self.footerNote : 0
        panel = CGRect(x: x, y: 0, width: left + width + right, height: size.height)
        slab = CGRect(x: x + left, y: Self.header, width: width, height: max(80, size.height - Self.header - Self.bottomMargin - footer))
        laneWidth = lane; self.gap = gap
    }
    func lane(_ index: Int) -> CGRect {
        CGRect(x: slab.minX + gap + Double(index) * (laneWidth + gap), y: slab.minY, width: laneWidth, height: slab.height)
    }
    var wellTop: Double { slab.minY + 10 }
    /// 0 (largest, at the well) ... 1 (far end).
    func y(_ position: Double) -> Double {
        let top = wellTop + Self.wellDepth + 14, bottom = slab.maxY - 14
        return top + max(0, bottom - top) * position
    }
    func bandRect(lane index: Int, band: GelBand) -> CGRect {
        let lane = lane(index), height = band.reference ? 7.0 : 5.0
        return CGRect(x: lane.minX + 5, y: y(band.position) - height / 2, width: lane.width - 10, height: height)
    }
    func hit(_ point: CGPoint, figure: GelFigure) -> GelHit? {
        guard let index = figure.lanes.indices.first(where: { lane($0).insetBy(dx: -gap / 2, dy: 0).contains(CGPoint(x: point.x, y: lane($0).midY)) }),
              point.y >= 0, point.y <= slab.maxY else { return nil }
        if point.y < slab.minY { return .header(lane: index) }
        let bands = figure.lanes[index].lane.bands
        guard let nearest = bands.indices.min(by: { abs(y(bands[$0].position) - point.y) < abs(y(bands[$1].position) - point.y) }),
              abs(y(bands[nearest].position) - point.y) <= 6 else { return nil }
        return .band(lane: index, band: nearest)
    }
    /// The band plus any band of the same lane drawn within 3 pt of it (visually co-migrating).
    func cluster(lane index: Int, band: Int, figure: GelFigure) -> [Int] {
        let bands = figure.lanes[index].lane.bands, center = y(bands[band].position)
        return bands.indices.filter { abs(y(bands[$0].position) - center) <= 3 }
    }
}

// MARK: - Drawing

/// The gel image. Its drawing depends only on `figure` and the view size, so it can be
/// rendered off-screen, e.g. `ImageRenderer(content: VirtualGelFigureView(figure: f).frame(width: f.idealWidth, height: 480))`.
/// The figure is always dark, like an imager photo, so it reads the same in both appearances.
struct VirtualGelFigureView: View, Equatable {
    let figure: GelFigure
    static func == (a: Self, b: Self) -> Bool { a.figure.key == b.figure.key }
    var body: some View {
        Canvas { context, size in GelRenderer.draw(figure, layout: GelLayout(size: size, figure: figure), in: &context) }
    }
}

enum GelRenderer {
    static let panel = Color(red: 0.075, green: 0.085, blue: 0.105)
    static let slabTop = Color(red: 0.145, green: 0.165, blue: 0.195), slabBottom = Color(red: 0.11, green: 0.125, blue: 0.15)
    static let band = Color(red: 0.86, green: 0.97, blue: 1.0), glow = Color(red: 0.35, green: 0.85, blue: 1.0)
    static let text = Color(white: 0.9), secondaryText = Color(white: 0.62), note = Color(red: 1.0, green: 0.78, blue: 0.4)

    static func draw(_ figure: GelFigure, layout: GelLayout, in context: inout GraphicsContext) {
        context.fill(Path(roundedRect: layout.panel, cornerRadius: 10), with: .color(panel))
        let slab = Path(roundedRect: layout.slab, cornerRadius: 4)
        // A flat fill under the gradient keeps the slab in SVG exports, which skip shadings.
        context.fill(slab, with: .color(slabBottom))
        context.fill(slab, with: .linearGradient(Gradient(colors: [slabTop, slabBottom]), startPoint: CGPoint(x: layout.slab.midX, y: layout.slab.minY),
                                                 endPoint: CGPoint(x: layout.slab.midX, y: layout.slab.maxY)))
        context.stroke(slab, with: .color(.white.opacity(0.08)), lineWidth: 1)
        for index in figure.lanes.indices {
            let lane = layout.lane(index)
            context.fill(Path(lane.insetBy(dx: 1, dy: 4)), with: .color(.white.opacity(0.018)))
            let well = Path(roundedRect: CGRect(x: lane.minX + 3, y: layout.wellTop, width: lane.width - 6, height: GelLayout.wellDepth), cornerRadius: 1.5)
            context.fill(well, with: .color(.black.opacity(0.55)))
            context.stroke(well, with: .color(.white.opacity(0.14)), lineWidth: 0.75)
        }
        // Brightness scales gently with DNA mass and is not quantitative.
        let bands = figure.lanes.indices.flatMap { index in
            figure.lanes[index].lane.bands.map { band in
                (rect: layout.bandRect(lane: index, band: band), opacity: figure.brightness(lane: index, band: band),
                 uncut: figure.lanes[index].sample?.digest.isUncutCircle == true,
                 // Ladder doublets ("500/517") are already named by their side label.
                 count: figure.lanes[index].sample == nil ? 1 : band.count)
            }
        }
        // One blurred layer for every glow, then the crisp bands on top.
        context.drawLayer { glowLayer in
            glowLayer.addFilter(.blur(radius: 3.5))
            for band in bands where !band.uncut {
                glowLayer.fill(Path(roundedRect: band.rect.insetBy(dx: -1, dy: -1), cornerRadius: 2), with: .color(glow.opacity(0.55 * band.opacity)))
            }
        }
        for band in bands {
            let path = Path(roundedRect: band.rect, cornerRadius: 2)
            if band.uncut {
                // No modelled position for circular forms: an outlined linear-length equivalent.
                context.fill(path, with: .color(Self.band.opacity(0.18)))
                context.stroke(path, with: .color(Self.band.opacity(0.8)), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
            } else {
                context.fill(path, with: .color(Self.band.opacity(band.opacity)))
            }
            if band.count > 1 { drawCount(band.count, at: band.rect, in: &context) }
        }
        drawLadderLabels(figure, layout: layout, in: &context)
        // Narrow lanes get a smaller caption over up to three lines.
        let narrow = layout.laneWidth < 50, lineHeight = narrow ? 11.5 : 13.0
        for (index, lane) in figure.lanes.enumerated() {
            let rect = layout.lane(index), width = rect.width + layout.gap - 2
            let font = Font.system(size: narrow ? 9.5 : 10.5, weight: lane.sample != nil ? .semibold : .regular)
            let lines = fittedLines(lane.caption, width: width, font: font, maximum: narrow ? 3 : 2, in: context)
            for (row, line) in lines.enumerated() {
                let y = GelLayout.header - 7 - Double(lines.count - 1 - row) * lineHeight
                context.draw(Text(line).font(font).foregroundColor(lane.sample != nil ? text : secondaryText), at: CGPoint(x: rect.midX, y: y), anchor: .bottom)
            }
            if lane.sample?.digest.isUncutCircle == true {
                let font = Font.system(size: 9, weight: .medium)
                let full = fittedLines("linear equivalent", width: width, font: font, maximum: 2, in: context)
                let caveat = full.last?.hasSuffix("…") == true ? fittedLines("linear equiv.", width: width, font: font, maximum: 2, in: context) : full
                for (row, line) in caveat.enumerated() {
                    context.draw(Text(line).font(font).foregroundColor(note), at: CGPoint(x: rect.midX, y: layout.slab.maxY + 4 + Double(row) * 11), anchor: .top)
                }
            }
        }
    }
    /// The listed band's outline; image export draws it when the selection is included.
    static func drawPinned(_ pinned: GelPin, figure: GelFigure, layout: GelLayout, in context: inout GraphicsContext) {
        guard let index = figure.lanes.firstIndex(where: { $0.id == pinned.lane }) else { return }
        for band in pinned.bands where figure.lanes[index].lane.bands.indices.contains(band) {
            context.stroke(Path(roundedRect: layout.bandRect(lane: index, band: figure.lanes[index].lane.bands[band]).insetBy(dx: -2.5, dy: -2.5), cornerRadius: 3),
                           with: .color(.orange), lineWidth: 1.5)
        }
    }
    private static func drawCount(_ count: Int, at band: CGRect, in context: inout GraphicsContext) {
        let label = context.resolve(Text("×\(count)").font(.system(size: 9, weight: .bold)).foregroundColor(note))
        let size = label.measure(in: CGSize(width: 60, height: 20))
        let badge = CGRect(x: band.maxX - size.width - 7, y: band.midY - 6.5, width: size.width + 6, height: 13)
        context.fill(Path(roundedRect: badge, cornerRadius: 6.5), with: .color(panel.opacity(0.9)))
        context.stroke(Path(roundedRect: badge, cornerRadius: 6.5), with: .color(note.opacity(0.7)), lineWidth: 0.75)
        context.draw(label, at: CGPoint(x: badge.midX, y: badge.midY))
    }
    /// Sizes beside each outer ladder; reference bands and the lane's ends win when labels would collide.
    private static func drawLadderLabels(_ figure: GelFigure, layout: GelLayout, in context: inout GraphicsContext) {
        let sides = [(0, true), (figure.lanes.count - 1, false)].filter { index, left in
            figure.lanes.indices.contains(index) && figure.lanes[index].ladder != nil && (left || index > 0)
        }
        for (index, left) in sides {
            let bands = figure.lanes[index].lane.bands
            let positions = bands.map { layout.y($0.position) }
            let priorities = bands.indices.map { bands[$0].reference ? 2 : ($0 == 0 || $0 == bands.count - 1 ? 1 : 0) }
            for bandIndex in GelPresentation.labelIndices(positions: positions, priorities: priorities, spacing: 11.5) {
                let band = bands[bandIndex], y = positions[bandIndex]
                let edge = left ? layout.slab.minX : layout.slab.maxX
                var tick = Path(); tick.move(to: CGPoint(x: edge, y: y)); tick.addLine(to: CGPoint(x: edge + (left ? -4 : 4), y: y))
                context.stroke(tick, with: .color(.white.opacity(0.35)), lineWidth: 1)
                let label = band.sizes.map { $0.formatted() }.joined(separator: "/")
                context.draw(Text(label).font(.system(size: 9.5, weight: band.reference ? .bold : .regular).monospacedDigit())
                                .foregroundColor(band.reference ? text : secondaryText),
                             at: CGPoint(x: edge + (left ? -7 : 7), y: y), anchor: left ? .trailing : .leading)
            }
        }
    }
    /// Word-wrapped lines that fit `width`; a line is cut with "…" when it is too wide or text remains.
    static func fittedLines(_ string: String, width: Double, font: Font, maximum: Int, in context: GraphicsContext) -> [String] {
        func fits(_ line: String) -> Bool { context.resolve(Text(line).font(font)).measure(in: CGSize(width: 10_000, height: 100)).width <= width }
        func truncated(_ line: String) -> String {
            var line = line
            while !line.isEmpty && !fits(line + "…") { line.removeLast() }
            return line.trimmingCharacters(in: .whitespaces) + "…"
        }
        var lines = [String](), words = string.split(separator: " ").map(String.init)[...]
        while !words.isEmpty && lines.count < maximum {
            var line = words.removeFirst()
            while let next = words.first, fits(line + " " + next) { line += " " + next; words.removeFirst() }
            lines.append(line)
        }
        return lines.enumerated().map { index, line in
            fits(line) && (index < lines.count - 1 || words.isEmpty) ? line : truncated(line)
        }
    }
}

// MARK: - Workspace

/// The Virtual Gel tab of a digest: lane controls, the gel, its hover readout and the listed band.
struct VirtualGelWorkspace: View {
    @ObservedObject var model: AppModel
    @State private var hovered: GelHit?
    @State private var selectedLane: UUID?
    /// The gel column's width; a narrow column lists fragments on two lines.
    @State private var columnWidth = 0.0
    @FocusState private var gelFocused: Bool

    var body: some View {
        let figure = model.virtualGelFigure()
        HStack(spacing: 0) {
            GelLanesPanel(model: model, selection: $selectedLane).frame(width: 236)
            Divider()
            if let figure {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("Virtual gel").font(.headline).fixedSize()
                        Text(figure.recordName).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                        Spacer(minLength: 8)
                        // A hint, so it gives way entirely rather than being truncated.
                        ViewThatFits(in: .horizontal) {
                            Text("Hover a band for details · click to list its fragments").font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                            Color.clear.frame(width: 0, height: 0)
                        }
                    }
                    GeometryReader { geo in
                        let _ = model.noteGelExport(GelExportCanvas(figure: figure, size: geo.size))
                        gel(figure, layout: GelLayout(size: geo.size, figure: figure))
                            .onChange(of: geo.size.width, initial: true) { _, width in columnWidth = width }
                    }
                        .frame(minHeight: 240)
                    caption(figure)
                    pinnedFragments(figure)
                }.padding(.horizontal, 16).padding(.vertical, 12)
                .onChange(of: figure.key) { hovered = nil }
            } else {
                ProgressView("Analyzing sites…").controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { model.seedGelLanes() }
        .onChange(of: model.activeID) { model.seedGelLanes(); hovered = nil; selectedLane = nil }
    }

    private func gel(_ figure: GelFigure, layout: GelLayout) -> some View {
        ZStack(alignment: .topLeading) {
            VirtualGelFigureView(figure: figure).equatable()
            Canvas { context, _ in drawHighlights(figure, layout: layout, in: &context) }.allowsHitTesting(false)
            if let hovered, let tip = tooltip(hovered, figure: figure, layout: layout) {
                tip.view.frame(width: tip.width, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                    .offset(x: tip.origin.x, y: tip.origin.y).allowsHitTesting(false)
            }
        }
        // The readout floats over the gel; it must never resize (and so redraw) the figure.
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            let hit: GelHit? = if case .active(let point) = phase { layout.hit(point, figure: figure) } else { nil }
            if hit != hovered { hovered = hit }
        }
        // Taps hit-test sample lanes only and list every co-migrating fragment.
        .gesture(SpatialTapGesture(count: 2).onEnded { event in
            guard case .band(let lane, let band)? = layout.hit(event.location, figure: figure) else { return }
            let fragments = self.fragments(lane: lane, bands: layout.cluster(lane: lane, band: band, figure: figure), figure: figure)
            if fragments.count == 1 { model.selectFragment(fragments[0]) }
        })
        .simultaneousGesture(SpatialTapGesture().onEnded { event in
            gelFocused = true
            guard case .band(let lane, let band)? = layout.hit(event.location, figure: figure), figure.lanes[lane].sample != nil else { pin(nil); return }
            pin(GelPin(lane: figure.lanes[lane].id, bands: layout.cluster(lane: lane, band: band, figure: figure)))
        })
        .contextMenu { contextMenu(figure, layout: layout) }
        .focusable().focused($gelFocused).focusEffectDisabled()
        .onKeyPress(.upArrow) { step(figure, layout: layout, by: -1) }
        .onKeyPress(.downArrow) { step(figure, layout: layout, by: 1) }
        .onKeyPress(.leftArrow) { stepLane(figure, layout: layout, by: -1) }
        .onKeyPress(.rightArrow) { stepLane(figure, layout: layout, by: 1) }
        .onKeyPress(.return) {
            guard let pinned = model.gelSession.pinned, let lane = figure.lanes.firstIndex(where: { $0.id == pinned.lane }) else { return .ignored }
            let fragments = self.fragments(lane: lane, bands: pinned.bands, figure: figure)
            guard fragments.count == 1 else { return .ignored }
            model.selectFragment(fragments[0]); return .handled
        }
        .onExitCommand { pin(nil) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Virtual gel")
        .accessibilityValue(figure.lanes.map { "\($0.caption): \($0.lane.bands.count) bands" }.joined(separator: "; "))
    }

    private func pin(_ pin: GelPin?) { if model.gelSession.pinned != pin { model.gelSession.pinned = pin } }

    private func drawHighlights(_ figure: GelFigure, layout: GelLayout, in context: inout GraphicsContext) {
        if let id = selectedLane, let index = figure.lanes.firstIndex(where: { $0.id == id.uuidString }) {
            context.stroke(Path(roundedRect: layout.lane(index).insetBy(dx: -2, dy: 2), cornerRadius: 3), with: .color(.accentColor.opacity(0.7)), lineWidth: 1.5)
        }
        if let pinned = model.gelSession.pinned { GelRenderer.drawPinned(pinned, figure: figure, layout: layout, in: &context) }
        if case .band(let lane, let band)? = hovered {
            context.stroke(Path(roundedRect: layout.bandRect(lane: lane, band: figure.lanes[lane].lane.bands[band]).insetBy(dx: -2, dy: -2), cornerRadius: 3),
                           with: .color(.white.opacity(0.85)), lineWidth: 1)
        }
    }

    /// Digest fragments in the given bands of a sample lane, largest first.
    private func fragments(lane: Int, bands: [Int], figure: GelFigure) -> [DigestFragment] {
        guard figure.lanes.indices.contains(lane), let sample = figure.lanes[lane].sample else { return [] }
        let lane = figure.lanes[lane].lane
        let ids = Set(bands.filter(lane.bands.indices.contains).flatMap { lane.bands[$0].digestFragmentIDs })
        return sample.digest.fragments.filter { ids.contains($0.id) }.sorted { ($0.length, $1.id) > ($1.length, $0.id) }
    }

    // MARK: Keyboard

    private func step(_ figure: GelFigure, layout: GelLayout, by offset: Int) -> KeyPress.Result {
        let samples = figure.lanes.indices.filter { figure.lanes[$0].sample != nil }
        guard let first = samples.first else { return .ignored }
        guard let pinned = model.gelSession.pinned, let lane = figure.lanes.firstIndex(where: { $0.id == pinned.lane }),
              let edge = offset < 0 ? pinned.bands.min() : pinned.bands.max() else {
            if !figure.lanes[first].lane.bands.isEmpty { pin(GelPin(lane: figure.lanes[first].id, bands: layout.cluster(lane: first, band: 0, figure: figure))) }
            return .handled
        }
        let next = edge + offset
        guard figure.lanes[lane].lane.bands.indices.contains(next) else { return .handled }
        pin(GelPin(lane: pinned.lane, bands: layout.cluster(lane: lane, band: next, figure: figure)))
        return .handled
    }
    private func stepLane(_ figure: GelFigure, layout: GelLayout, by offset: Int) -> KeyPress.Result {
        let samples = figure.lanes.indices.filter { figure.lanes[$0].sample != nil && !figure.lanes[$0].lane.bands.isEmpty }
        guard let pinned = model.gelSession.pinned, let current = samples.firstIndex(where: { figure.lanes[$0].id == pinned.lane }),
              let band = pinned.bands.first else { return step(figure, layout: layout, by: 0) }
        guard samples.indices.contains(current + offset) else { return .handled }
        let from = figure.lanes[samples[current]].lane.bands[band].position, target = samples[current + offset]
        let bands = figure.lanes[target].lane.bands
        guard let nearest = bands.indices.min(by: { abs(bands[$0].position - from) < abs(bands[$1].position - from) }) else { return .handled }
        pin(GelPin(lane: figure.lanes[target].id, bands: layout.cluster(lane: target, band: nearest, figure: figure)))
        return .handled
    }

    // MARK: Readouts

    @ViewBuilder private func contextMenu(_ figure: GelFigure, layout: GelLayout) -> some View {
        if case .band(let lane, let band)? = hovered, figure.lanes[lane].sample != nil {
            ForEach(fragments(lane: lane, bands: layout.cluster(lane: lane, band: band, figure: figure), figure: figure)) { fragment in
                Button("Show Fragment \(fragment.id + 1) (\(fragment.length.formatted()) bp) on Map") { model.selectFragment(fragment) }
            }
            Divider()
        }
        let laneIndex: Int? = switch hovered { case .band(let lane, _)?, .header(let lane)?: lane; case nil: nil }
        if let laneIndex, let spec = figure.lanes[laneIndex].sample?.spec {
            Button("Remove Lane “\(spec.label)”") { model.editGelLanes { $0.removeAll { $0.id == spec.id } } }
            Divider()
        }
        Button("Add Current Digest as Lane") { model.addCurrentDigestAsGelLane() }
            .disabled(model.currentDigestOnGel || model.gelSession.lanes.count >= VirtualGel.maximumSampleLanes)
        Divider()
        Button("Export Image…") { model.performImageExport(.export(.gel)) }.disabled(!model.canExportImage)
        Button("Copy Image") { model.performImageExport(.copy(.gel)) }.disabled(!model.canExportImage)
    }

    private struct Tooltip { let origin: CGPoint; let width: Double; let view: AnyView }
    private func tooltip(_ hit: GelHit, figure: GelFigure, layout: GelLayout) -> Tooltip? {
        let laneIndex: Int, title: String, lines: [String], footnote: String?
        switch hit {
        case .header(let lane):
            laneIndex = lane
            let item = figure.lanes[lane]
            if let ladder = item.ladder {
                title = ladder.label
                lines = ["\(ladder.vendor) · catalog \(ladder.id) · \(ladder.bands.count) bands" + (ladder.loadMicrograms.map { " · masses for \($0.formatted()) µg" } ?? "")]
                footnote = ladder.source
            } else if let sample = item.sample {
                title = item.lane.label
                lines = ["\(sample.spec.defaultLabel) · \(sample.digest.fragments.count) fragment\(sample.digest.fragments.count == 1 ? "" : "s") in \(item.lane.bands.count) band\(item.lane.bands.count == 1 ? "" : "s")"]
                footnote = sample.digest.isUncutCircle ? Self.uncutNote : nil
            } else { return nil }
        case .band(let lane, let band):
            laneIndex = lane
            let item = figure.lanes[lane], gelBand = item.lane.bands[band]
            if let ladder = item.ladder {
                title = gelBand.labels.joined(separator: " + ") + (gelBand.reference ? " · reference band" : "")
                let mass = gelBand.nanograms.map { ng in "\(ng.formatted()) ng" + (ladder.loadMicrograms.map { " per \($0.formatted()) µg loaded" } ?? "") } ?? "Mass not published"
                lines = [mass, "\(ladder.label) · \(ladder.id)"]
                footnote = ladder.source
            } else if let sample = item.sample {
                let fragments = self.fragments(lane: lane, bands: layout.cluster(lane: lane, band: band, figure: figure), figure: figure)
                title = fragments.count == 1 ? "\(fragments[0].length.formatted()) bp" : "\(fragments.count) fragments co-migrate"
                let bytes = model.sequenceBytes
                lines = fragments.prefix(6).map { "\($0.length.formatted()) bp · \(GelFragmentText.coordinates($0, digest: sample.digest)) · \(GelFragmentText.ends($0, digest: sample.digest, bytes: bytes))" }
                    + (fragments.count > 6 ? ["and \(fragments.count - 6) more"] : [])
                footnote = sample.digest.isUncutCircle ? Self.uncutNote : (fragments.count == 1 ? "Click to list · double-click to show on map" : "Click to list the fragments")
            } else { return nil }
        }
        let view = VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 12, weight: .semibold))
            ForEach(Array(lines.enumerated()), id: \.offset) { Text($1).font(.system(size: 11)).lineLimit(2) }
            if let footnote { Text(footnote).font(.caption2).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle) }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        let rect = layout.lane(laneIndex), height = 30 + Double(lines.count) * 17 + (footnote == nil ? 0 : 28)
        let y: Double = switch hit { case .band(let lane, let band): layout.y(figure.lanes[lane].lane.bands[band].position) - 16; case .header: layout.slab.minY + 4 }
        // Beside the lane, flipping left when the view is too narrow on the right.
        // Up to 272 pt, never wider than the gel view.
        let width = min(272, layout.size.width)
        let x = rect.maxX + 12 + width <= layout.size.width ? rect.maxX + 12 : max(0, rect.minX - 12 - width)
        return Tooltip(origin: CGPoint(x: x, y: min(max(0, y), max(0, layout.size.height - height))), width: width, view: AnyView(view))
    }
    static let uncutNote = "Uncut circle: drawn at its linear-length equivalent. Supercoiled and nicked forms run differently and are not modelled."

    private func caption(_ figure: GelFigure) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Log-linear migration estimate (\(figure.gel.minimumBP.formatted())–\(figure.gel.maximumBP.formatted()) bp). Gel percentage, topology and digestion completeness are not modelled; brightness only hints at DNA mass.")
            if figure.hasUncutCircle { Text(Self.uncutNote).foregroundStyle(.orange) }
        }
        // Wrapped in full before the flexible gel takes the rest. Not fixedSize: this column has
        // no fixed width, and a zero-width minimum-size pass would make the window thousands of points tall.
        .font(.caption).foregroundStyle(.secondary).layoutPriority(1)
    }

    @ViewBuilder private func pinnedFragments(_ figure: GelFigure) -> some View {
        if let pinned = model.gelSession.pinned, let lane = figure.lanes.firstIndex(where: { $0.id == pinned.lane }), let sample = figure.lanes[lane].sample {
            let fragments = self.fragments(lane: lane, bands: pinned.bands, figure: figure), bytes = model.sequenceBytes
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("\(figure.lanes[lane].lane.label) · \(fragments.count == 1 ? "1 fragment" : "\(fragments.count) fragments co-migrate in this band")")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Button { pin(nil) } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.borderless).foregroundStyle(.secondary).help("Close (Esc)")
                }
                let compact = columnWidth > 0 && columnWidth < 480, rows = CGFloat(fragments.count) * (compact ? 38 : 25) + 4
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(fragments) { fragment in
                            Button { model.selectFragment(fragment) } label: {
                                Group {
                                    if compact {
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 10) {
                                                Text("Fragment \(fragment.id + 1)")
                                                Text("\(fragment.length.formatted()) bp")
                                                Spacer(minLength: 4)
                                                Text("Show on Map").foregroundStyle(Color.accentColor)
                                            }
                                            Text(GelFragmentText.coordinates(fragment, digest: sample.digest) + " · " + GelFragmentText.ends(fragment, digest: sample.digest, bytes: bytes))
                                                .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                        }
                                    } else {
                                        HStack(spacing: 10) {
                                            Text("Fragment \(fragment.id + 1)").frame(width: 84, alignment: .leading)
                                            Text("\(fragment.length.formatted()) bp").frame(width: 84, alignment: .trailing)
                                            Text(GelFragmentText.coordinates(fragment, digest: sample.digest)).frame(minWidth: 120, alignment: .leading)
                                            Text(GelFragmentText.ends(fragment, digest: sample.digest, bytes: bytes)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                                            Text("Show on Map").foregroundStyle(Color.accentColor)
                                        }
                                    }
                                }.font(.system(size: 11, design: .monospaced)).padding(.vertical, 4).contentShape(Rectangle())
                            }.buttonStyle(.plain).help("Select this fragment in the sequence and maps")
                            Divider()
                        }
                    }
                }
                // Up to two rows stay visible in a short window; the gel (240 pt minimum) gives way first.
                .frame(minHeight: min(compact ? 80 : 54, rows), maxHeight: min(150, rows))
            }
        }
    }
}

enum GelFragmentText {
    static func coordinates(_ fragment: DigestFragment, digest: DigestResult) -> String {
        if digest.isUncutCircle { return "whole circle" }
        return "\(fragment.start + 1) → \(fragment.end == 0 ? digest.length : fragment.end)\(fragment.wrapsOrigin ? " · wraps" : "")"
    }
    /// Enzyme and single-stranded end on each side, as the fragment table shows them.
    static func ends(_ fragment: DigestFragment, digest: DigestResult, bytes: [UInt8]) -> String {
        if digest.isUncutCircle { return "no ends" }
        func end(_ sites: [RestrictionSite]) -> String {
            guard let first = sites.first else { return "native" }
            let names = Array(Set(sites.map(\.enzyme.name))).sorted().joined(separator: ",")
            if sites.contains(where: { $0.bottomCut != first.bottomCut }) { return names + " mixed" }
            let overhang = first.overhangSequence(bytes, topology: digest.topology)
            return names + (overhang.isEmpty ? " blunt" : " \(overhang)")
        }
        return "\(end(fragment.left)) | \(end(fragment.right))"
    }
}

// MARK: - Lane controls

struct GelLanesPanel: View {
    @ObservedObject var model: AppModel
    @Binding var selection: UUID?
    @State private var adding = false
    @State private var editing: UUID?

    var body: some View {
        let lanes = model.gelSession.lanes, full = lanes.count >= VirtualGel.maximumSampleLanes
        VStack(alignment: .leading, spacing: 0) {
            heading("LADDERS")
            VStack(alignment: .leading, spacing: 6) {
                ladderMenu(0)
                ladderMenu(1)
            }.padding(.horizontal, 12)
            Divider().padding(.vertical, 10)
            HStack {
                heading("SAMPLE LANES")
                Spacer()
                Text("\(lanes.count) of \(VirtualGel.maximumSampleLanes)").font(.caption2).foregroundStyle(.secondary).padding(.trailing, 12)
            }
            if lanes.isEmpty {
                Text("No sample lanes. Add the current digest or choose enzymes for a lane.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 12).padding(.vertical, 6)
            } else {
                List(selection: $selection) {
                    ForEach(Array(lanes.enumerated()), id: \.element.id) { index, lane in row(lane, number: index + 1, count: lanes.count).tag(lane.id) }
                        .onMove { from, to in model.editGelLanes { $0.move(fromOffsets: from, toOffset: to) } }
                }
                .listStyle(.plain).scrollContentBackground(.hidden).scrollDisabled(true)
                .frame(height: CGFloat(lanes.count) * 48 + 4)
                .onDeleteCommand { if let selection { remove(selection) } }
            }
            VStack(alignment: .leading, spacing: 6) {
                Button { model.addCurrentDigestAsGelLane() } label: {
                    Label("Add Current Digest as Lane", systemImage: "plus.rectangle.on.rectangle").frame(maxWidth: .infinity)
                }
                .disabled(model.currentDigestEnzymes == nil || model.currentDigestOnGel || full)
                .help(full ? "A gel holds at most \(VirtualGel.maximumSampleLanes) sample lanes; remove one first."
                      : model.currentDigestOnGel ? "The current digest is already on the gel." : "Add the digest you ran as another lane")
                if let current = model.currentDigestEnzymes {
                    Text("Current digest: \(current.joined(separator: " + "))\(model.currentDigestOnGel ? " · on the gel" : "")")
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                }
                Button { adding = true } label: { Label("Add Lane…", systemImage: "plus").frame(maxWidth: .infinity) }
                    .disabled(full || model.activeRestrictionResults.isEmpty)
                    .help(full ? "A gel holds at most \(VirtualGel.maximumSampleLanes) sample lanes; remove one first." : "Choose enzymes for a new lane, or none for uncut DNA")
                    .popover(isPresented: $adding, arrowEdge: .trailing) {
                        GelLanePicker(model: model, title: "Add Lane", initial: []) { model.addGelLane($0) }
                    }
            }.controlSize(.small).padding(.horizontal, 12).padding(.top, 10)
            Spacer(minLength: 8)
            Text("Lanes are temporary and belong to this tab. Drag to reorder; labels default to the enzyme names.")
                .font(.caption2).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true).padding(12)
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 6)
    }

    /// Left (index 0) is required; right (index 1) is optional.
    private func ladderMenu(_ index: Int) -> some View {
        let ids = model.gelLadders.map(\.id), current = ids.indices.contains(index) ? LadderCatalog.ladder(id: ids[index]) : nil
        let vendors = LadderCatalog.ladders.map(\.vendor).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        func choose(_ id: String?) {
            var next = ids
            if index == 0, let id { next[0] = id } else if let id { next = [next[0], id] } else { next = [next[0]] }
            model.gelLadderIDs = next
        }
        return HStack(spacing: 6) {
            Text(index == 0 ? "Left" : "Right").font(.caption).foregroundStyle(.secondary).frame(width: 32, alignment: .leading)
            Menu {
                if index == 1 {
                    Toggle("None", isOn: Binding(get: { current == nil }, set: { if $0 { choose(nil) } }))
                    Divider()
                }
                ForEach(vendors, id: \.self) { vendor in
                    Section(vendor) {
                        ForEach(LadderCatalog.ladders.filter { $0.vendor == vendor }) { ladder in
                            Toggle("\(ladder.name) · \(ladder.id)", isOn: Binding(get: { current?.id == ladder.id }, set: { if $0 { choose(ladder.id) } }))
                        }
                    }
                }
            } label: {
                Text(current?.label ?? "None").lineLimit(1).truncationMode(.middle)
            }
            .controlSize(.small)
            .help(current.map { "\($0.label) (\($0.id)) · \($0.source)" } ?? "Add a second ladder on the right of the samples")
        }
    }

    private func row(_ lane: GelLaneSpec, number: Int, count: Int) -> some View {
        let digest = model.gelDigest(lane.enzymes)
        let detail = digest.map { "\($0.fragments.count) fragment\($0.fragments.count == 1 ? "" : "s")\($0.isUncutCircle ? " · uncut circle" : "")" } ?? "Analyzing…"
        return HStack(spacing: 6) {
            Text("\(number)").font(.system(size: 10, weight: .bold).monospacedDigit()).foregroundStyle(.secondary)
                .frame(width: 16, height: 16).background(Circle().fill(Color.secondary.opacity(0.15)))
            VStack(alignment: .leading, spacing: 1) {
                TextField("Lane label", text: Binding(get: { lane.customLabel }, set: { model.renameGelLane(lane.id, to: $0) }), prompt: Text(lane.defaultLabel))
                    .textFieldStyle(.plain).font(.system(size: 12, weight: .medium))
                Text(lane.enzymes.isEmpty ? "Uncut · \(detail)" : "\(lane.defaultLabel) · \(detail)").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Menu {
                laneActions(lane, number: number, count: count)
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Lane actions")
                .popover(isPresented: Binding(get: { editing == lane.id }, set: { if !$0 { editing = nil } }), arrowEdge: .trailing) {
                    GelLanePicker(model: model, title: "Update Lane", initial: Set(lane.enzymes)) { enzymes in
                        model.editGelLanes { lanes in if let index = lanes.firstIndex(where: { $0.id == lane.id }) { lanes[index].enzymes = enzymes } }
                    }
                }
            Button { remove(lane.id) } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.borderless).foregroundStyle(.secondary).help("Remove lane")
        }
        .padding(.vertical, 3)
        .contextMenu { laneActions(lane, number: number, count: count) }
    }

    @ViewBuilder private func laneActions(_ lane: GelLaneSpec, number: Int, count: Int) -> some View {
        Button("Edit Enzymes…") { editing = lane.id }
        Button("Use Enzyme Names as Label") { model.renameGelLane(lane.id, to: "") }.disabled(lane.customLabel.isEmpty)
        Divider()
        Button("Move Up") { model.moveGelLane(lane.id, by: -1) }.disabled(number == 1)
        Button("Move Down") { model.moveGelLane(lane.id, by: 1) }.disabled(number == count)
        Divider()
        Button("Remove Lane") { remove(lane.id) }
    }

    private func remove(_ id: UUID) {
        model.editGelLanes { $0.removeAll { $0.id == id } }
        if selection == id { selection = nil }
    }
}

/// Compact enzyme chooser for one lane; only enzymes that cut the record are offered.
struct GelLanePicker: View {
    @ObservedObject var model: AppModel
    let title: String
    let commit: ([String]) -> Void
    @State private var chosen: Set<String>
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, title: String, initial: Set<String>, commit: @escaping ([String]) -> Void) {
        self.model = model; self.title = title; self.commit = commit
        _chosen = State(initialValue: initial)
    }

    var body: some View {
        let results = model.activeRestrictionResults
        let trimmed = query.trimmingCharacters(in: .whitespaces), motif = trimmed.uppercased()
        let isMotif = motif.count >= 3 && motif.allSatisfy { "ACGTRYSWKMBDHVN".contains($0) }
        let cutters = RestrictionCatalog.enzymes.filter { enzyme in
            !(results[enzyme.name] ?? []).isEmpty
                && (trimmed.isEmpty || enzyme.name.localizedCaseInsensitiveContains(trimmed) || (isMotif && enzyme.recognition.contains(motif)))
        }
        let ordered = GelLaneSpec.catalogOrder(chosen), preview = model.gelDigest(ordered)
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            TextField("Enzyme or site (GAATTC)", text: $query).textFieldStyle(.roundedBorder)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(cutters) { enzyme in
                        let count = results[enzyme.name]?.count ?? 0, on = chosen.contains(enzyme.name)
                        Button {
                            if on { chosen.remove(enzyme.name) } else { chosen.insert(enzyme.name) }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: on ? "checkmark.circle.fill" : "circle").foregroundStyle(on ? Color.accentColor : Color.secondary)
                                Text(enzyme.name).font(.system(size: 12, weight: count == 1 ? .bold : .regular))
                                Spacer(minLength: 4)
                                Text(enzyme.recognition).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                                Text("\(count)").font(.system(size: 11, design: .monospaced)).frame(minWidth: 22, alignment: .trailing)
                            }.padding(.horizontal, 8).frame(height: 24).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    if cutters.isEmpty {
                        Text(trimmed.isEmpty ? "Analyzing sites…" : "No cutting enzyme matches “\(trimmed)”.")
                            .font(.caption).foregroundStyle(.secondary).padding(8)
                    }
                }
            }
            .frame(height: 230)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
            Text(ordered.isEmpty ? "No enzymes: uncut DNA" : ordered.joined(separator: " + "))
                .font(.system(size: 12, weight: .medium)).lineLimit(2)
            Text(preview.map { digest in
                digest.isUncutCircle ? "Uncut circle · drawn at its linear-length equivalent"
                    : "\(digest.fragments.count) fragment\(digest.fragments.count == 1 ? "" : "s") · " + digest.fragments.map(\.length).sorted(by: >).prefix(8).map { $0.formatted() }.joined(separator: ", ") + (digest.fragments.count > 8 ? "…" : "") + " bp"
            } ?? " ").font(.caption).foregroundStyle(.secondary).lineLimit(2)
            HStack {
                Button("Clear") { chosen = [] }.disabled(chosen.isEmpty)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(ordered.isEmpty && title == "Add Lane" ? "Add Uncut Lane" : title) { commit(ordered); dismiss() }
                    .keyboardShortcut(.defaultAction).disabled(preview == nil)
            }
        }.padding(14).frame(width: 340)
    }
}
