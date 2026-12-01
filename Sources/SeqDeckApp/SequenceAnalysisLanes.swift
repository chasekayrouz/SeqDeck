import AppKit
import SeqDeckCore

/// ORF arrows and reading-frame translations for the nucleotide canvas. Display only.
/// The canvas owns its rows and asks for the extra height above the bases (ORF sub-lanes,
/// then forward translations) and below the bottom strand (reverse translations). ORF pieces
/// are bucketed by row when the wrapping changes; translations are computed for drawn rows only.
@MainActor final class SequenceAnalysisLanes {
    enum Hit: Equatable { case orf(Int), residue(TranslationLane, DisplayCodon, index: Int?) }
    enum Change { case none, paint, layout }
    struct Geometry { let left: CGFloat; let baseWidth: CGFloat; let residueHeight: CGFloat; let residueFont: NSFont; let threeLetter: Bool }
    private struct Placement { let orf: Int; let range: Range<Int>; let lane: Int; let headLower: Bool; let headUpper: Bool }

    private var input = AnalysisLaneInput()
    private var recordID = ""
    private var checksum = ""
    private var bases: [UInt8] = []
    private var orfs: [OpenReadingFrame] = []
    private var above: [TranslationLane] = []
    private var below: [TranslationLane] = []
    private var selection: SequenceSelection?
    private var forwardReading: SelectionTranslation?
    private var reverseReading: SelectionTranslation?
    private var selectedORF: Int?
    private var columns = 0
    private var placements: [[Placement]] = []
    private var laneCounts: [Int] = []
    private var labelWidths: [CGFloat] = []
    private var orfLabels: [String] = []
    private struct LaneKey: Hashable { let start: Int; let lane: TranslationLane }
    private struct PreparedLane {
        let codons: [DisplayCodon]
        let text: NSAttributedString
        let textX: CGFloat
    }
    // Bounded to nearby rows rather than all six translations of an entire molecule.
    private var prepared: [LaneKey: PreparedLane] = [:]
    private var paintKey: (font: NSFont, width: CGFloat, left: CGFloat, threeLetter: Bool, dark: Bool)?
    private let orfHeight: CGFloat = 11, orfStep: CGFloat = 15
    private let labelFont = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .semibold)
    private let gutterFont = NSFont.monospacedSystemFont(ofSize: 9, weight: .regular)
    private var advance: (font: NSFont?, width: CGFloat) = (nil, 0)
    private static let right: NSParagraphStyle = { let style = NSMutableParagraphStyle(); style.alignment = .right; return style }()
    private static let center: NSParagraphStyle = { let style = NSMutableParagraphStyle(); style.alignment = .center; style.lineBreakMode = .byClipping; return style }()

    var isEmpty: Bool { orfs.isEmpty && above.isEmpty && below.isEmpty }

    func attach(recordID: String, checksum: String, bases: [UInt8]) {
        guard recordID != self.recordID || checksum != self.checksum else { return }
        self.recordID = recordID; self.checksum = checksum; self.bases = bases
        placements = []; laneCounts = []; columns = 0
        prepared.removeAll(keepingCapacity: true)
    }

    /// Takes the latest settings and selection; reports whether rows need new heights.
    func update(_ input: AnalysisLaneInput, selection: SequenceSelection?) -> Change {
        var change = Change.none
        if input != self.input {
            let lanes = input.mode.lanes
            let orfsChanged = input.orfs != self.input.orfs
            change = orfsChanged || lanes.above.count != above.count || lanes.below.count != below.count ? .layout : .paint
            self.input = input
            if orfsChanged {
                orfs = input.orfs?.ready == true ? input.orfs!.orfs : []
                labelWidths = Array(repeating: -1, count: orfs.count)
                orfLabels = orfs.map { "\($0.readingFrame.label) · \($0.aminoAcids) aa" }
            }
            above = lanes.above; below = lanes.below
        }
        if change != .none || selection != self.selection {
            // Selection drags leave the checksum-bound frame rows warm.
            if selection != self.selection {
                prepared = prepared.filter { if case .selection = $0.key.lane { return false }; return true }
            }
            self.selection = selection
            forwardReading = above.contains(.selection(reverse: false)) ? selection.flatMap { SelectionTranslation($0, reverse: false) } : nil
            reverseReading = below.contains(.selection(reverse: true)) ? selection.flatMap { SelectionTranslation($0, reverse: true) } : nil
            selectedORF = match(selection)
            if change == .none { change = .paint }
        }
        return change
    }
    /// The ORF whose span is exactly the selection, if any (binary search by start).
    private func match(_ selection: SequenceSelection?) -> Int? {
        guard let selection, let first = selection.ranges.first, !orfs.isEmpty else { return nil }
        var low = 0, high = orfs.count
        while low < high { let mid = (low + high) / 2; if orfs[mid].start < first.lowerBound { low = mid + 1 } else { high = mid } }
        while low < orfs.count && orfs[low].start == first.lowerBound {
            if orfs[low].count == selection.count && orfs[low].pieces(length: bases.count) == selection.ranges { return low }
            low += 1
        }
        return nil
    }

    /// Buckets ORF pieces by row and packs each row's pieces into sub-lanes in frame order.
    func layout(columns: Int, length: Int) {
        if columns != self.columns { prepared.removeAll(keepingCapacity: true) }
        self.columns = columns
        let rowCount = columns > 0 ? (length + columns - 1) / columns : 0
        guard !orfs.isEmpty, rowCount > 0, length == bases.count else { placements = []; laneCounts = []; return }
        var buckets = [[Placement]](repeating: [], count: rowCount)
        for (index, orf) in orfs.enumerated() {
            let pieces = orf.pieces(length: length)
            for (number, piece) in pieces.enumerated() where !piece.isEmpty {
                // The 3′ (stop) end: the last piece's end going forward, the first piece's start in reverse.
                let headPiece = orf.reverse ? number == 0 : number == pieces.count - 1
                for row in piece.lowerBound / columns...(piece.upperBound - 1) / columns {
                    let clip = max(piece.lowerBound, row * columns)..<min(piece.upperBound, (row + 1) * columns, length)
                    buckets[row].append(Placement(orf: index, range: clip, lane: 0,
                                                  headLower: headPiece && orf.reverse && clip.lowerBound == piece.lowerBound,
                                                  headUpper: headPiece && !orf.reverse && clip.upperBound == piece.upperBound))
                }
            }
        }
        placements = buckets.map { entries in
            guard !entries.isEmpty else { return entries }
            let sorted = entries.sorted { (ORFResult.lane(orfs[$0.orf]), $0.range.lowerBound) < (ORFResult.lane(orfs[$1.orf]), $1.range.lowerBound) }
            var ends = [(frame: Int, end: Int)]()
            return sorted.map { piece in
                let frame = ORFResult.lane(orfs[piece.orf])
                let lane = ends.firstIndex { $0.frame == frame && $0.end <= piece.range.lowerBound } ?? ends.count
                if lane == ends.count { ends.append((frame, 0)) }
                ends[lane].end = piece.range.upperBound
                return Placement(orf: piece.orf, range: piece.range, lane: lane, headLower: piece.headLower, headUpper: piece.headUpper)
            }
        }
        laneCounts = placements.map { ($0.map(\.lane).max() ?? -1) + 1 }
    }

    // MARK: Geometry
    private func orfBlock(_ row: Int) -> CGFloat {
        let lanes = row < laneCounts.count ? laneCounts[row] : 0
        return lanes > 0 ? CGFloat(lanes) * orfStep + 4 : 0
    }
    private func laneHeight(_ residueHeight: CGFloat) -> CGFloat { residueHeight + 1 }
    func heightAbove(row: Int, residueHeight: CGFloat) -> CGFloat {
        orfBlock(row) + (above.isEmpty ? 0 : CGFloat(above.count) * laneHeight(residueHeight) + 4)
    }
    func heightBelow(residueHeight: CGFloat) -> CGFloat { below.isEmpty ? 0 : CGFloat(below.count) * laneHeight(residueHeight) + 6 }
    /// Tops of the ORF block and the forward translation lanes; the block ends 9 points above the bases.
    private func tops(row: Int, baseY: CGFloat, residueHeight: CGFloat) -> (orf: CGFloat, translation: CGFloat) {
        let orf = baseY - 9 - heightAbove(row: row, residueHeight: residueHeight)
        return (orf, orf + orfBlock(row))
    }

    // MARK: Drawing
    func draw(range: Range<Int>, baseY: CGFloat, belowY: CGFloat, geometry g: Geometry, cg: CGContext, dark: Bool) {
        guard columns > 0, !isEmpty else { return }
        let row = range.lowerBound / columns, top = tops(row: row, baseY: baseY, residueHeight: g.residueHeight)
        if row < placements.count, !placements[row].isEmpty { drawORFs(placements[row], range: range, top: top.orf, g: g, cg: cg, dark: dark) }
        let step = laneHeight(g.residueHeight)
        for (index, lane) in above.enumerated() { drawLane(lane, range: range, y: top.translation + CGFloat(index) * step, g: g, cg: cg, dark: dark) }
        for (index, lane) in below.enumerated() { drawLane(lane, range: range, y: belowY + 3 + CGFloat(index) * step, g: g, cg: cg, dark: dark) }
    }
    private func drawORFs(_ pieces: [Placement], range: Range<Int>, top: CGFloat, g: Geometry, cg: CGContext, dark: Bool) {
        let colors = ORFStyle.colors(dark: dark), edges = ORFStyle.edges(dark: dark), inks = ORFStyle.inks(dark: dark)
        for piece in pieces {
            let lane = ORFResult.lane(orfs[piece.orf]), selected = piece.orf == selectedORF
            let rect = CGRect(x: g.left + CGFloat(piece.range.lowerBound - range.lowerBound) * g.baseWidth, y: top + CGFloat(piece.lane) * orfStep,
                              width: max(2, CGFloat(piece.range.count) * g.baseWidth), height: orfHeight)
            let head = min(6, rect.width / 2)
            cg.move(to: CGPoint(x: piece.headLower ? rect.minX + head : rect.minX, y: rect.minY))
            cg.addLine(to: CGPoint(x: piece.headUpper ? rect.maxX - head : rect.maxX, y: rect.minY))
            if piece.headUpper { cg.addLine(to: CGPoint(x: rect.maxX, y: rect.midY)) }
            cg.addLine(to: CGPoint(x: piece.headUpper ? rect.maxX - head : rect.maxX, y: rect.maxY))
            cg.addLine(to: CGPoint(x: piece.headLower ? rect.minX + head : rect.minX, y: rect.maxY))
            if piece.headLower { cg.addLine(to: CGPoint(x: rect.minX, y: rect.midY)) }
            cg.closePath()
            cg.setFillColor(colors[lane].cgColor)
            cg.setStrokeColor((selected ? NSColor.controlAccentColor : edges[lane]).cgColor); cg.setLineWidth(selected ? 1.6 : 0.6)
            cg.drawPath(using: .fillStroke)
            // Labels only where they fit; each row piece of a long ORF carries its own.
            let label = orfLabels[piece.orf]
            if labelWidths[piece.orf] < 0 { labelWidths[piece.orf] = (label as NSString).size(withAttributes: [.font: labelFont]).width }
            if rect.width - 2 * head - 6 >= labelWidths[piece.orf] {
                (label as NSString).draw(in: CGRect(x: rect.minX + head, y: rect.minY - 0.5, width: rect.width - 2 * head, height: orfHeight + 1),
                                         withAttributes: [.font: labelFont, .foregroundColor: inks[lane], .paragraphStyle: Self.center])
            }
        }
    }
    private func drawLane(_ lane: TranslationLane, range: Range<Int>, y: CGFloat, g: Geometry, cg: CGContext, dark: Bool) {
        let content = prepareLane(lane, range: range, g: g, dark: dark)
        guard !content.codons.isEmpty else { return }
        let soft: Bool = { if case .frame = lane { return true }; return false }()
        let palette = dark ? ResiduePalette.dark : ResiduePalette.light
        let height = g.residueHeight - 2
        (lane.gutter as NSString).draw(in: CGRect(x: 3, y: y + (height - 12) / 2, width: g.left - 10, height: 12),
                                       withAttributes: [.font: gutterFont, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: Self.right])
        for codon in content.codons {
            let index = ResiduePalette.index(codon.residue)
            cg.setFillColor(soft ? palette.softFill[index] : palette.fill[index])
            // Sort three coordinates without a temporary positions array.
            var a = codon.first, b = codon.middle, c = codon.last
            if a > b { swap(&a, &b) }; if b > c { swap(&b, &c) }; if a > b { swap(&a, &b) }
            var start = -1, end = -1
            func box() { if start >= 0 { addBox(CGRect(x: g.left + CGFloat(start - range.lowerBound) * g.baseWidth + 0.5, y: y, width: CGFloat(end - start + 1) * g.baseWidth - 1, height: height), cg: cg); start = -1 } }
            func visit(_ p: Int) {
                guard range.contains(p) else { box(); return }
                if start >= 0 && p == end + 1 { end = p } else { box(); start = p; end = p }
            }
            visit(a); visit(b); visit(c); box()
            cg.fillPath()
        }
        content.text.draw(at: CGPoint(x: content.textX, y: y + (height - g.residueFont.boundingRectForFont.height) / 2))
    }
    /// Build codons, residue strings and attribute runs only on a row-cache miss.
    private func prepareLane(_ lane: TranslationLane, range: Range<Int>, g: Geometry, dark: Bool) -> PreparedLane {
        if paintKey?.font !== g.residueFont || paintKey?.width != g.baseWidth || paintKey?.left != g.left || paintKey?.threeLetter != g.threeLetter || paintKey?.dark != dark {
            prepared.removeAll(keepingCapacity: true)
            paintKey = (g.residueFont, g.baseWidth, g.left, g.threeLetter, dark)
        }
        let key = LaneKey(start: range.lowerBound, lane: lane)
        if let cached = prepared[key] { return cached }
        var codons: [DisplayCodon]
        let soft: Bool
        switch lane {
        case .frame(let frame): codons = frame.codons(bases, touching: range); soft = true
        case .selection(let reverse):
            codons = (reverse ? reverseReading : forwardReading)?.codons(bases, touching: range) ?? []; soft = false
            if reverse { codons.reverse() }
        }
        let palette = dark ? ResiduePalette.dark : ResiduePalette.light
        if advance.font !== g.residueFont { advance = (g.residueFont, ("M" as NSString).size(withAttributes: [.font: g.residueFont]).width) }
        var xs = [CGFloat](), letters = "", inks = [NSColor]()
        xs.reserveCapacity(codons.count * 3); inks.reserveCapacity(codons.count * 3)
        func center(_ position: Int) -> CGFloat { g.left + (CGFloat(position - range.lowerBound) + 0.5) * g.baseWidth }
        for codon in codons {
            let index = ResiduePalette.index(codon.residue)
            // Codons may be split by a join or clipped by a row boundary.
            var a = codon.first, b = codon.middle, c = codon.last
            if a > b { swap(&a, &b) }; if b > c { swap(&b, &c) }; if a > b { swap(&a, &b) }
            let ink = soft ? palette.softInk[index] : palette.ink[index]
            if g.threeLetter && c - a == 2 && range.contains(a) && range.contains(c) {
                for (offset, letter) in Translation.threeLetter(codon.residue).enumerated() { xs.append(center(a + offset)); letters.append(letter); inks.append(ink) }
            } else if range.contains(codon.middle) {
                xs.append(center(codon.middle)); letters.append(codon.residue); inks.append(ink)
            }
        }
        // One kerned string per lane and row; each letter lands on its base's center.
        let text = NSMutableAttributedString(string: letters, attributes: [.font: g.residueFont])
        for i in xs.indices {
            text.addAttribute(.foregroundColor, value: inks[i], range: NSRange(location: i, length: 1))
            if i + 1 < xs.count { text.addAttribute(.kern, value: xs[i + 1] - xs[i] - advance.width, range: NSRange(location: i, length: 1)) }
        }
        let value = PreparedLane(codons: codons, text: text, textX: (xs.first ?? g.left) - advance.width / 2)
        if prepared.count >= 384 { prepared.removeAll(keepingCapacity: true) }
        prepared[key] = value
        return value
    }
    /// A rounded box added to the current path without allocating a CGPath.
    private func addBox(_ r: CGRect, cg: CGContext) {
        guard r.width > 0 else { return }
        let radius = min(2.5, r.width / 2, r.height / 2)
        cg.move(to: CGPoint(x: r.minX + radius, y: r.minY))
        cg.addArc(tangent1End: CGPoint(x: r.maxX, y: r.minY), tangent2End: CGPoint(x: r.maxX, y: r.maxY), radius: radius)
        cg.addArc(tangent1End: CGPoint(x: r.maxX, y: r.maxY), tangent2End: CGPoint(x: r.minX, y: r.maxY), radius: radius)
        cg.addArc(tangent1End: CGPoint(x: r.minX, y: r.maxY), tangent2End: CGPoint(x: r.minX, y: r.minY), radius: radius)
        cg.addArc(tangent1End: CGPoint(x: r.minX, y: r.minY), tangent2End: CGPoint(x: r.maxX, y: r.minY), radius: radius)
        cg.closePath()
    }

    // MARK: Hit testing
    func hit(_ point: CGPoint, range: Range<Int>, baseY: CGFloat, belowY: CGFloat, geometry g: Geometry) -> Hit? {
        guard columns > 0, !isEmpty, point.x >= g.left else { return nil }
        let row = range.lowerBound / columns, top = tops(row: row, baseY: baseY, residueHeight: g.residueHeight)
        let column = range.lowerBound + Int((point.x - g.left) / g.baseWidth)
        guard column < range.upperBound else { return nil }
        if point.y >= top.orf && point.y < top.translation {
            guard row < placements.count else { return nil }
            let lane = Int((point.y - top.orf) / orfStep)
            guard point.y - top.orf - CGFloat(lane) * orfStep <= orfHeight + 1 else { return nil }
            return placements[row].first { $0.lane == lane && $0.range.contains(column) }.map { .orf($0.orf) }
        }
        let step = laneHeight(g.residueHeight)
        func residue(_ lanes: [TranslationLane], top: CGFloat) -> Hit? {
            guard !lanes.isEmpty, point.y >= top, point.y < top + CGFloat(lanes.count) * step else { return nil }
            let lane = lanes[Int((point.y - top) / step)]
            switch lane {
            case .frame(let frame):
                return frame.codons(bases, touching: column..<(column + 1)).first.map { .residue(lane, $0, index: nil) }
            case .selection(let reverse):
                guard let reading = reverse ? reverseReading : forwardReading, let index = reading.codonIndices(touching: column..<(column + 1)).first,
                      let codon = reading.codon(index, dna: bases) else { return nil }
                return .residue(lane, codon, index: index)
            }
        }
        return residue(above, top: top.translation) ?? residue(below, top: belowY + 3)
    }
    func describe(_ hit: Hit) -> (status: String?, card: [String]?) {
        switch hit {
        case .orf(let index):
            guard orfs.indices.contains(index) else { return (nil, nil) }
            let info = ORFStyle.describe(orfs[index], length: bases.count)
            return (info.status, info.card)
        case .residue(let lane, let codon, let index):
            let triplet = String(decoding: codon.positions.map { lane.reverse ? DNAAlphabet.complement(bases[$0]) : bases[$0] }, as: UTF8.self)
            let sorted = codon.positions.sorted()
            let span = sorted[2] - sorted[0] == 2 ? "\((sorted[0] + 1).formatted())–\((sorted[2] + 1).formatted())" : sorted.map { ($0 + 1).formatted() }.joined(separator: ", ")
            let name = codon.residue == "*" ? "Stop" : Translation.threeLetter(codon.residue)
            let source: String
            switch lane {
            case .frame(let frame): source = "Frame \(frame.label)"
            case .selection(let reverse): source = "Selection \(reverse ? "reverse" : "forward") strand · residue \(((index ?? 0) + 1).formatted())"
            }
            return ("\(source) · \(name) (\(codon.residue)) · codon \(triplet) · bases \(span)",
                    ["\(name) (\(codon.residue)) · \(source)", "Codon \(triplet) · bases \(span)", "Click to select the codon"])
        }
    }
    func action(for hit: Hit) -> AnalysisAction? {
        switch hit {
        case .orf(let index): return orfs.indices.contains(index) ? .selectORF(orfs[index], reveal: false) : nil
        case .residue(let lane, let codon, _): return .selectCodon(codon.positions, reverse: lane.reverse)
        }
    }
    func addMenuItems(_ hit: Hit, to menu: NSMenu, allowsAnnotation: Bool, perform: @escaping (AnalysisAction) -> Void) {
        switch hit {
        case .orf(let index):
            guard orfs.indices.contains(index) else { return }
            AnalysisAction.addORFItems(orfs[index], to: menu, allowsAnnotation: allowsAnnotation, perform: perform)
        case .residue(let lane, let codon, _):
            menu.addItem(ClosureMenuItem(title: "Select Codon") { perform(.selectCodon(codon.positions, reverse: lane.reverse)) })
            if case .selection(let reverse) = lane {
                menu.addItem(ClosureMenuItem(title: "Copy Selection Translation") { perform(.copySelectionTranslation(reverse: reverse)) })
            }
        }
    }
}
