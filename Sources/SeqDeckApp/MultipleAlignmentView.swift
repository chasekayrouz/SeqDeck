import AppKit
import SwiftUI
import SeqDeckCore

/// Codons of one CDS placed on alignment columns, in column order. Display only.
struct CodonTrack {
    struct Mark {
        let low: Int, high: Int, center: Int
        let reference: Character
        /// nil when the read's codon is not determinable (gap, insertion inside, uncovered).
        let queryCodon: String?
        /// nil when the read's codon is ambiguous (X).
        let query: Character?
    }
    let featureID: String
    let label: String
    let marks: [Mark]
    var span: ClosedRange<Int>? { marks.isEmpty ? nil : (marks.map(\.low).min()!...marks.map(\.high).max()!) }

    /// `column` maps a reference position to an alignment column, or nil when it is not shown.
    static func tracks(_ translation: AlignmentTranslation, column: (Int) -> Int?) -> [CodonTrack] {
        translation.cds.map { cds in
            var marks = [Mark]()
            marks.reserveCapacity(cds.codons.count)
            for codon in cds.codons {
                let columns = codon.referencePositions.compactMap(column)
                guard columns.count == 3, var low = columns.min(), var high = columns.max() else { continue }
                // A codon split across the origin of a reference-ordered layout is drawn at its middle base.
                if high - low > 30 { low = columns[1]; high = columns[1] }
                marks.append(Mark(low: low, high: high, center: columns[1], reference: codon.referenceResidue,
                                  queryCodon: codon.queryCodon, query: codon.queryResidue))
            }
            marks.sort { $0.low < $1.low }
            return CodonTrack(featureID: cds.featureID, label: cds.label, marks: marks)
        }
    }
    /// Greedy lanes so that CDS sharing a lane never overlap in columns.
    static func lanes(_ tracks: [CodonTrack]) -> (lane: [Int], count: Int) {
        var ends = [Int](), lane = [Int](repeating: -1, count: tracks.count)
        for index in tracks.indices.sorted(by: { (tracks[$0].span?.lowerBound ?? 0) < (tracks[$1].span?.lowerBound ?? 0) }) {
            guard let span = tracks[index].span else { continue }
            let free = ends.firstIndex { $0 < span.lowerBound } ?? ends.count
            if free == ends.count { ends.append(span.upperBound) } else { ends[free] = span.upperBound }
            lane[index] = free
        }
        return (lane, ends.count)
    }
    /// Marks intersecting a column range (binary search on the sorted lows).
    func marks(in range: Range<Int>) -> ArraySlice<Mark> {
        var lo = 0, hi = marks.count
        while lo < hi { let mid = (lo + hi) / 2; if marks[mid].low < range.lowerBound - 40 { lo = mid + 1 } else { hi = mid } }
        var end = lo
        while end < marks.count && marks[end].low < range.upperBound { end += 1 }
        return marks[lo..<end]
    }

    /// Created once: every track of every visible row draws residues on each redraw.
    private static let font = NSFont.monospacedSystemFont(ofSize: 10, weight: .medium)
    /// Monospaced, so every residue letter has this size.
    private static let letterSize = ("M" as NSString).size(withAttributes: [.font: font])

    /// Draws residue letters of one lane band. Query marks highlight residues that differ.
    static func draw(_ marks: ArraySlice<Mark>, query: Bool, threeLetter: Bool, band: CGRect, x: (Int) -> CGFloat, cell: CGFloat, visible: ((Mark) -> Bool)? = nil) {
        guard !marks.isEmpty else { return }
        let font = Self.font
        for mark in marks {
            if let visible, !visible(mark) { continue }
            let residue: Character, color: NSColor
            if query {
                guard mark.queryCodon != nil else {
                    draw("?", at: x(mark.center), band: band, cell: cell, font: font, color: .tertiaryLabelColor); continue
                }
                guard let read = mark.query else {
                    NSColor.systemOrange.withAlphaComponent(0.2).setFill()
                    CGRect(x: x(mark.low), y: band.minY, width: x(mark.high) + cell - x(mark.low), height: band.height).fill()
                    draw("X", at: x(mark.center), band: band, cell: cell, font: font, color: .labelColor); continue
                }
                residue = read
                if read != mark.reference {
                    NSColor.systemRed.withAlphaComponent(0.2).setFill()
                    CGRect(x: x(mark.low), y: band.minY, width: x(mark.high) + cell - x(mark.low), height: band.height).fill()
                    color = .labelColor
                } else { color = .secondaryLabelColor }
            } else { residue = mark.reference; color = .secondaryLabelColor }
            let ink = residue == "*" ? NSColor.systemRed : color
            if threeLetter && mark.high - mark.low == 2 {
                for (offset, letter) in Translation.threeLetter(residue).enumerated() {
                    draw(letter, at: x(mark.low + offset), band: band, cell: cell, font: font, color: ink)
                }
            } else { draw(residue, at: x(mark.center), band: band, cell: cell, font: font, color: ink) }
        }
    }
    private static func draw(_ letter: Character, at x: CGFloat, band: CGRect, cell: CGFloat, font: NSFont, color: NSColor) {
        let text = String(letter) as NSString, attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let size = letterSize
        text.draw(at: CGPoint(x: x + (cell - size.width) / 2, y: band.minY + (band.height - size.height) / 2), withAttributes: attributes)
    }
}

/// Geometry and drawing of a multiple alignment; a pure function of its inputs so it can
/// also render off-screen. Only the requested columns and rows are drawn.
struct MultipleAlignmentRenderer {
    let alignment: MultipleAlignment
    /// Per row (0 = reference) codon tracks in reference CDS order; empty when unavailable.
    let tracks: [[CodonTrack]]
    let lane: [Int]
    let lanes: Int
    let laneLabels: [String]
    /// Row names and lane labels fitted to the gutter once; truncation measures repeatedly.
    private let fittedNames: [String], fittedLaneLabels: [String]
    /// Drawing only; changing these keeps the codon tracks.
    var threeLetter: Bool
    var dots: Bool
    let cell: CGFloat = 11, pad: CGFloat = 8, baseHeight: CGFloat = 20, laneHeight: CGFloat = 15, gap: CGFloat = 7
    let gutter: CGFloat = 176, header: CGFloat = 50
    let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
    /// Off while drawing for image export, which fills its own page (ImageExport.swift).
    var paintsBackground = true

    init(alignment: MultipleAlignment, translations: [AlignmentTranslation?], showTranslations: Bool, threeLetter: Bool, dots: Bool) {
        self.alignment = alignment; self.threeLetter = threeLetter; self.dots = dots
        let columns = alignment.referenceColumns
        let column: (Int) -> Int? = { columns.indices.contains($0) ? columns[$0] : nil }
        let reference = showTranslations ? translations.compactMap { $0 }.first : nil
        if let reference {
            let base = CodonTrack.tracks(reference, column: column)
            tracks = [base] + translations.map { $0.map { CodonTrack.tracks($0, column: column) } ?? [] }
            (lane, lanes) = CodonTrack.lanes(base)
            let assigned = lane
            laneLabels = (0..<lanes).map { l in base.indices.filter { assigned[$0] == l }.map { base[$0].label }.joined(separator: ", ") }
        } else { tracks = Array(repeating: [], count: alignment.rows.count); lane = []; lanes = 0; laneLabels = [] }
        let width = gutter
        fittedNames = alignment.rows.map { row in
            let arrow = row.isReference ? "" : (row.orientation == .forward ? "→ " : "← ")
            return VisualizationStyle.fitted(arrow + (row.isReference ? "Reference · " + row.name : row.name), width: width - 20, size: 11)
        }
        fittedLaneLabels = laneLabels.map { VisualizationStyle.fitted($0, width: width - 30, size: 9) }
    }

    var rowHeight: CGFloat { baseHeight + CGFloat(lanes) * laneHeight + gap }
    var size: CGSize { CGSize(width: pad * 2 + CGFloat(alignment.columns.count) * cell, height: CGFloat(alignment.rows.count) * rowHeight + 8) }
    func x(_ column: Int) -> CGFloat { pad + CGFloat(column) * cell }
    func rowY(_ row: Int) -> CGFloat { 4 + CGFloat(row) * rowHeight }
    func column(at x: CGFloat) -> Int { min(max(0, Int(floor((x - pad) / cell))), max(0, alignment.columns.count - 1)) }
    func row(at y: CGFloat) -> Int? { let r = Int(floor((y - 4) / rowHeight)); return alignment.rows.indices.contains(r) ? r : nil }
    func columns(in rect: CGRect) -> Range<Int> {
        let total = alignment.columns.count
        let first = max(0, Int(floor((rect.minX - pad) / cell)) - 1), last = min(total, Int(ceil((rect.maxX - pad) / cell)) + 1)
        return first < last ? first..<last : 0..<0
    }

    /// Alignment grid in document coordinates (flipped). `only` limits drawing to exact columns.
    func drawGrid(_ rect: CGRect, selectedRow: Int?, selection: Range<Int>?, only: Range<Int>? = nil, onlyRows: Range<Int>? = nil) {
        if paintsBackground { NSColor.textBackgroundColor.setFill(); rect.fill() }
        let visible = only ?? columns(in: rect)
        guard !visible.isEmpty else { return }
        let advance = ("A" as NSString).size(withAttributes: [.font: font]).width
        let referenceCells = alignment.rows[0].bases
        for r in onlyRows ?? alignment.rows.indices {
            let row = alignment.rows[r]
            let y = rowY(r)
            guard y < rect.maxY, y + rowHeight > rect.minY else { continue }
            if r == selectedRow {
                NSColor.controlAccentColor.withAlphaComponent(0.07).setFill()
                CGRect(x: rect.minX, y: y - 2, width: rect.width, height: rowHeight - gap + 4).fill()
            }
            // Difference tints, batched per kind; outside cells get a faint "not covered" rule.
            var tints = [DifferenceKind: [CGRect]](), outside = [CGRect]()
            var text = [UInt8](), colors = [(NSRange, NSColor)]()
            text.reserveCapacity(visible.count)
            var runStart = 0, runColor: NSColor = .labelColor
            func color(_ value: NSColor, _ index: Int) {
                if value != runColor { if index > runStart { colors.append((NSRange(location: runStart, length: index - runStart), runColor)) }; runStart = index; runColor = value }
            }
            for c in visible {
                let cell = row.bases[c], reference = referenceCells[c], insertion = alignment.columns[c].isInsertion
                let index = c - visible.lowerBound
                var symbol = cell, ink = NSColor.labelColor
                if row.isReference {
                    if cell == MultipleAlignment.gap { ink = .tertiaryLabelColor }
                } else if cell == MultipleAlignment.outside {
                    outside.append(CGRect(x: x(c), y: y + baseHeight / 2 - 0.5, width: self.cell, height: 1))
                } else if cell == MultipleAlignment.gap {
                    if insertion { ink = .quaternaryLabelColor } else { ink = .labelColor; tints[.deletion, default: []].append(CGRect(x: x(c), y: y, width: self.cell, height: baseHeight)) }
                } else if insertion {
                    tints[.insertion, default: []].append(CGRect(x: x(c), y: y, width: self.cell, height: baseHeight))
                } else if !Self.plain(cell) || !Self.plain(reference) {
                    tints[.ambiguous, default: []].append(CGRect(x: x(c), y: y, width: self.cell, height: baseHeight))
                } else if cell != reference {
                    tints[.substitution, default: []].append(CGRect(x: x(c), y: y, width: self.cell, height: baseHeight))
                } else {
                    ink = .secondaryLabelColor
                    if dots { symbol = 46 } // "."
                }
                if cell == MultipleAlignment.outside { symbol = 32 }
                text.append(symbol); color(ink, index)
            }
            if text.count > runStart { colors.append((NSRange(location: runStart, length: text.count - runStart), runColor)) }
            for (kind, rects) in tints { NSColor(differenceColor(kind)).withAlphaComponent(0.2).setFill(); rects.forEach { $0.fill() } }
            NSColor.tertiaryLabelColor.withAlphaComponent(0.35).setFill(); outside.forEach { $0.fill() }
            let attributed = NSMutableAttributedString(string: String(decoding: text, as: UTF8.self), attributes: [.font: font, .kern: cell - advance])
            for (range, ink) in colors { attributed.addAttribute(.foregroundColor, value: ink, range: range) }
            attributed.draw(at: CGPoint(x: x(visible.lowerBound) + (cell - advance) / 2, y: y + (baseHeight - 15) / 2))
            // Amino-acid lanes under the row.
            if lanes > 0, r < tracks.count {
                let rowCells = row.bases
                for (index, track) in tracks[r].enumerated() where index < lane.count && lane[index] >= 0 {
                    let band = CGRect(x: 0, y: y + baseHeight + CGFloat(lane[index]) * laneHeight, width: 0, height: laneHeight - 1)
                    // A query codon outside a partial read's coverage is not drawn at all.
                    CodonTrack.draw(track.marks(in: visible), query: !row.isReference, threeLetter: threeLetter, band: band, x: x, cell: cell,
                                    visible: { mark in
                                        if let only {
                                            if threeLetter && mark.high - mark.low == 2 {
                                                guard only.contains(mark.low), only.contains(mark.high) else { return false }
                                            } else if !only.contains(mark.center) { return false }
                                        }
                                        return row.isReference || (rowCells[mark.low] != MultipleAlignment.outside && rowCells[mark.high] != MultipleAlignment.outside)
                                    })
                }
            }
        }
        if let selection, selection.overlaps(visible) {
            NSColor.selectedTextBackgroundColor.withAlphaComponent(0.35).setFill()
            CGRect(x: x(selection.lowerBound), y: rect.minY, width: CGFloat(selection.count) * cell, height: rect.height).fill()
        }
    }

    /// Ruler, consensus and agreement for columns, with `offset` the document x at the left edge.
    func drawHeader(width: CGFloat, offset: CGFloat, selection: Range<Int>?, only: Range<Int>? = nil) {
        if paintsBackground { NSColor.textBackgroundColor.setFill(); CGRect(x: 0, y: 0, width: width, height: header).fill() }
        let visible = only ?? columns(in: CGRect(x: offset, y: 0, width: width, height: 1))
        let small = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular)
        let advance = ("A" as NSString).size(withAttributes: [.font: font]).width
        func local(_ c: Int) -> CGFloat { x(c) - offset }
        if let selection, selection.overlaps(visible) {
            NSColor.selectedTextBackgroundColor.withAlphaComponent(0.35).setFill()
            CGRect(x: local(selection.lowerBound), y: 0, width: CGFloat(selection.count) * cell, height: header).fill()
        }
        var consensus = [UInt8](), inks = [NSColor]()
        for c in visible {
            let column = alignment.columns[c]
            if let p = column.referencePosition {
                if p == 0 || (p + 1) % 10 == 0 {
                    NSColor.tertiaryLabelColor.setFill(); CGRect(x: local(c) + cell / 2, y: 13, width: 1, height: 5).fill()
                    ("\(p + 1)" as NSString).draw(at: CGPoint(x: local(c) + 1, y: 1), withAttributes: [.font: small, .foregroundColor: NSColor.secondaryLabelColor])
                } else if (p + 1) % 5 == 0 {
                    NSColor.quaternaryLabelColor.setFill(); CGRect(x: local(c) + cell / 2, y: 15, width: 1, height: 3).fill()
                }
            } else {
                NSColor.systemBlue.withAlphaComponent(0.6).setFill(); CGRect(x: local(c) + 1, y: 15, width: cell - 2, height: 3).fill()
            }
            // Agreement: green when every covering read agrees exactly; otherwise the
            // dominant difference, stronger as more reads differ.
            if column.depth > 0 {
                let differing = column.depth - column.exact
                let counts: [(DifferenceKind, Int)] = [(.substitution, column.substitutions), (.insertion, column.insertions), (.deletion, column.deletions), (.ambiguous, column.ambiguous)]
                let dominant = counts.max { $0.1 < $1.1 }
                let fill: NSColor = differing == 0 || dominant?.1 == 0 ? NSColor.systemGreen.withAlphaComponent(0.35)
                    : NSColor(differenceColor(dominant!.0)).withAlphaComponent(0.3 + 0.6 * CGFloat(differing) / CGFloat(column.depth))
                fill.setFill(); CGRect(x: local(c), y: 41, width: cell, height: 6).fill()
            }
            // Blank without coverage; "." when the most frequent symbol is tied.
            consensus.append(column.depth == 0 ? 32 : column.consensus ?? 46)
            let reference = alignment.rows[0].bases[c]
            inks.append(column.consensus == nil ? .tertiaryLabelColor : column.consensus == reference ? .secondaryLabelColor : .labelColor)
        }
        guard !visible.isEmpty else { return }
        let attributed = NSMutableAttributedString(string: String(decoding: consensus, as: UTF8.self), attributes: [.font: font, .kern: cell - advance])
        for (index, ink) in inks.enumerated() { attributed.addAttribute(.foregroundColor, value: ink, range: NSRange(location: index, length: 1)) }
        attributed.draw(at: CGPoint(x: local(visible.lowerBound) + (cell - advance) / 2, y: 22))
        NSColor.separatorColor.setFill(); CGRect(x: 0, y: header - 1, width: width, height: 1).fill()
    }

    /// Row names, with `offset` the document y at the top edge.
    func drawNames(height: CGFloat, offset: CGFloat, selectedRow: Int?, only: Range<Int>? = nil) {
        if paintsBackground { NSColor.textBackgroundColor.setFill(); CGRect(x: 0, y: 0, width: gutter, height: height).fill() }
        let name = NSFont.systemFont(ofSize: 11), bold = NSFont.systemFont(ofSize: 11, weight: .semibold), small = NSFont.systemFont(ofSize: 9)
        for r in only ?? alignment.rows.indices {
            let row = alignment.rows[r]
            let y = rowY(r) - offset
            guard y < height, y + rowHeight > 0 else { continue }
            if r == selectedRow {
                NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
                CGRect(x: 0, y: y - 2, width: gutter, height: rowHeight - gap + 4).fill()
            }
            (fittedNames[r] as NSString).draw(at: CGPoint(x: 10, y: y + 3), withAttributes: [.font: row.isReference || r == selectedRow ? bold : name,
                                                                                             .foregroundColor: NSColor.labelColor])
            if r < tracks.count, !tracks[r].isEmpty {
                for (l, fitted) in fittedLaneLabels.enumerated() {
                    (fitted as NSString).draw(at: CGPoint(x: 20, y: y + baseHeight + CGFloat(l) * laneHeight + 1), withAttributes: [.font: small, .foregroundColor: NSColor.tertiaryLabelColor])
                }
            }
        }
        NSColor.separatorColor.setFill(); CGRect(x: gutter - 1, y: 0, width: 1, height: height).fill()
    }

    /// Bases of a row in columns, without gaps or uncovered cells.
    func bases(row: Int, columns range: Range<Int>) -> String {
        let cells = alignment.rows[row].bases[range.clamped(to: alignment.columns.indices)]
        return String(decoding: cells.filter { $0 != MultipleAlignment.gap && $0 != MultipleAlignment.outside }, as: UTF8.self)
    }
    private static func plain(_ base: UInt8) -> Bool { base == 65 || base == 67 || base == 71 || base == 84 }
}

/// Fixed corner, ruler and names around a scrolling grid; the ruler and names follow the scroll.
final class MultipleAlignmentContainer: NSView {
    let scroll = NSScrollView()
    let grid = MultipleAlignmentGrid()
    let ruler = MultipleAlignmentHeader()
    let names = MultipleAlignmentNames()
    let corner = MultipleAlignmentCorner()
    var renderer: MultipleAlignmentRenderer? {
        didSet { grid.renderer = renderer; ruler.renderer = renderer; names.renderer = renderer; needsLayout = true; refresh() }
    }
    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.hasHorizontalScroller = true; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.drawsBackground = true; scroll.backgroundColor = .textBackgroundColor; scroll.automaticallyAdjustsContentInsets = false
        scroll.documentView = grid
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        [scroll, ruler, names, corner].forEach(addSubview)
        // Names and lane labels of a partly visible row must not draw over the readout below.
        [ruler, names, corner].forEach { $0.clipsToBounds = true }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { NotificationCenter.default.removeObserver(self) }
    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        guard let renderer else { return }
        let g = renderer.gutter, h = renderer.header
        corner.frame = CGRect(x: 0, y: 0, width: g, height: h)
        ruler.frame = CGRect(x: g, y: 0, width: max(0, bounds.width - g), height: h)
        names.frame = CGRect(x: 0, y: h, width: g, height: max(0, bounds.height - h))
        scroll.frame = CGRect(x: g, y: h, width: max(0, bounds.width - g), height: max(0, bounds.height - h))
        grid.setFrameSize(NSSize(width: max(renderer.size.width, scroll.contentSize.width), height: max(renderer.size.height, scroll.contentSize.height)))
        refresh()
    }
    /// The grid is the scroll view's document, so AppKit redraws only the strips a scroll exposes.
    @objc private func scrolled() {
        let origin = scroll.contentView.bounds.origin
        if ruler.offset != origin.x { ruler.offset = origin.x; ruler.needsDisplay = true }
        if names.offset != origin.y { names.offset = origin.y; names.needsDisplay = true }
    }
    private func refresh() {
        let origin = scroll.contentView.bounds.origin
        ruler.offset = origin.x; names.offset = origin.y
        ruler.needsDisplay = true; names.needsDisplay = true; grid.needsDisplay = true
    }
    /// Scrolls columns into the horizontal centre and a row into view.
    func reveal(_ columns: Range<Int>, row: Int?) {
        guard let renderer, !columns.isEmpty else { return }
        let visible = scroll.contentView.bounds
        let mid = (renderer.x(columns.lowerBound) + renderer.x(columns.upperBound)) / 2
        var x = visible.minX
        if renderer.x(columns.lowerBound) < visible.minX || renderer.x(columns.upperBound) > visible.maxX { x = mid - visible.width / 2 }
        var y = visible.minY
        if let row {
            let top = renderer.rowY(row), bottom = top + renderer.rowHeight
            if top < visible.minY || bottom > visible.maxY { y = top - max(0, (visible.height - renderer.rowHeight) / 2) }
        }
        let maxX = max(0, grid.frame.width - visible.width), maxY = max(0, grid.frame.height - visible.height)
        scroll.contentView.scroll(to: CGPoint(x: min(max(0, x), maxX), y: min(max(0, y), maxY)))
        scroll.reflectScrolledClipView(scroll.contentView)
    }
}

final class MultipleAlignmentCorner: NSView {
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill(); bounds.fill()
        Self.drawLabels(bounds)
    }
    /// Row titles beside the ruler; image export repeats them above each block.
    static func drawLabels(_ bounds: CGRect) {
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.secondaryLabelColor]
        ("Reference position" as NSString).draw(at: CGPoint(x: bounds.minX + 10, y: bounds.minY + 3), withAttributes: attributes)
        ("Consensus" as NSString).draw(at: CGPoint(x: bounds.minX + 10, y: bounds.minY + 24), withAttributes: attributes)
        ("Agreement" as NSString).draw(at: CGPoint(x: bounds.minX + 10, y: bounds.minY + 37), withAttributes: [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.tertiaryLabelColor])
        NSColor.separatorColor.setFill()
        CGRect(x: bounds.minX, y: bounds.maxY - 1, width: bounds.width, height: 1).fill(); CGRect(x: bounds.maxX - 1, y: bounds.minY, width: 1, height: bounds.height).fill()
    }
}

final class MultipleAlignmentHeader: NSView {
    var renderer: MultipleAlignmentRenderer?
    var offset: CGFloat = 0
    var selection: Range<Int>? { didSet { if oldValue != selection { needsDisplay = true } } }
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) { renderer?.drawHeader(width: bounds.width, offset: offset, selection: selection) }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

final class MultipleAlignmentNames: NSView {
    var renderer: MultipleAlignmentRenderer?
    var offset: CGFloat = 0
    var selectedRow: Int? { didSet { if oldValue != selectedRow { needsDisplay = true } } }
    var onSelectRow: ((Int) -> Void)?
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) { renderer?.drawNames(height: bounds.height, offset: offset, selectedRow: selectedRow) }
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let row = renderer?.row(at: point.y + offset), row > 0 { onSelectRow?(row) }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

final class MultipleAlignmentGrid: NSView {
    var renderer: MultipleAlignmentRenderer?
    var selection: Range<Int>?, selectedRow: Int?
    /// Columns, clicked row (nil while dragging) and whether to show them in the sequence.
    var onSelect: ((Range<Int>?, Int?, Bool) -> Void)?
    private var anchor: Int?
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func draw(_ dirtyRect: NSRect) { renderer?.drawGrid(dirtyRect, selectedRow: selectedRow, selection: selection) }
    /// Redraws only the columns entering or leaving the selection and the rows whose highlight changed.
    func update(selection: Range<Int>?, selectedRow: Int?) {
        defer { self.selection = selection; self.selectedRow = selectedRow }
        guard let renderer else { needsDisplay = true; return }
        for range in Self.changedColumns(self.selection, selection) {
            setNeedsDisplay(CGRect(x: renderer.x(range.lowerBound) - 1, y: bounds.minY, width: CGFloat(range.count) * renderer.cell + 2, height: bounds.height))
        }
        if self.selectedRow != selectedRow {
            for row in [self.selectedRow, selectedRow].compactMap({ $0 }) {
                setNeedsDisplay(CGRect(x: bounds.minX, y: renderer.rowY(row) - 3, width: bounds.width, height: renderer.rowHeight + 6))
            }
        }
    }
    /// At most two runs covering every column selected in exactly one of `old` and `new`.
    static func changedColumns(_ old: Range<Int>?, _ new: Range<Int>?) -> [Range<Int>] {
        switch (old, new) {
        case let (old?, new?):
            return [min(old.lowerBound, new.lowerBound)..<max(old.lowerBound, new.lowerBound),
                    min(old.upperBound, new.upperBound)..<max(old.upperBound, new.upperBound)].filter { !$0.isEmpty }
        case let (old?, nil): return old.isEmpty ? [] : [old]
        case let (nil, new?): return new.isEmpty ? [] : [new]
        case (nil, nil): return []
        }
    }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let renderer, !renderer.alignment.columns.isEmpty else { return }
        let point = convert(event.locationInWindow, from: nil), column = renderer.column(at: point.x)
        if event.modifierFlags.contains(.shift), let selection {
            let low = min(selection.lowerBound, column), high = max(selection.upperBound - 1, column)
            anchor = selection.lowerBound == low ? low : high
            onSelect?(low..<(high + 1), nil, false); return
        }
        anchor = column
        onSelect?(column..<(column + 1), renderer.row(at: point.y), event.clickCount == 2)
    }
    override func mouseDragged(with event: NSEvent) {
        autoscroll(with: event)
        guard let renderer, let anchor else { return }
        let column = renderer.column(at: convert(event.locationInWindow, from: nil).x)
        onSelect?(min(anchor, column)..<(max(anchor, column) + 1), nil, false)
    }
    override func keyDown(with event: NSEvent) {
        guard let renderer, let selection else { super.keyDown(with: event); return }
        let total = renderer.alignment.columns.count, extend = event.modifierFlags.contains(.shift)
        switch event.keyCode {
        case 123, 124: // ← → move the column; with ⇧ extend from the anchor
            let step = event.keyCode == 123 ? -1 : 1, range: Range<Int>
            if extend {
                let anchor = self.anchor ?? selection.lowerBound
                let moving = selection.lowerBound == anchor ? selection.upperBound - 1 : selection.lowerBound
                let next = min(max(0, moving + step), total - 1)
                range = min(anchor, next)..<(max(anchor, next) + 1)
            } else {
                let next = min(max(0, (step < 0 ? selection.lowerBound : selection.upperBound - 1) + step), total - 1)
                anchor = next; range = next..<(next + 1)
            }
            onSelect?(range, nil, false)
            let edge = range.lowerBound == (anchor ?? range.lowerBound) ? range.upperBound - 1 : range.lowerBound
            (superview?.superview?.superview as? MultipleAlignmentContainer)?.reveal(edge..<(edge + 1), row: nil)
        case 36, 76: onSelect?(selection, nil, true) // Return shows the reference bases in the sequence
        default: super.keyDown(with: event)
        }
    }
    @objc func copy(_ sender: Any?) {
        guard let renderer, let selection else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(renderer.bases(row: selectedRow ?? 0, columns: selection), forType: .string)
    }
    override func selectAll(_ sender: Any?) {
        guard let renderer, !renderer.alignment.columns.isEmpty else { return }
        onSelect?(renderer.alignment.columns.indices, nil, false)
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

struct MultipleAlignmentCanvas: NSViewRepresentable {
    let alignment: MultipleAlignment
    let translations: [AlignmentTranslation?]
    let showTranslations: Bool
    let threeLetter: Bool
    let dots: Bool
    let annotationVersion: Int
    let selectedRow: Int?
    let selection: Range<Int>?
    let target: Range<Int>?
    let navigationToken: Int
    let onSelect: (Range<Int>?, Int?, Bool) -> Void
    let onSelectRow: (Int) -> Void

    final class Coordinator { var key = ""; var token = -1 }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> MultipleAlignmentContainer { MultipleAlignmentContainer() }
    func updateNSView(_ view: MultipleAlignmentContainer, context: Context) {
        // Rebuild codon placement only when its inputs change, never per scroll, selection or drawing option.
        let key = alignment.comparisons.map(\.analysisID.uuidString).joined() + "|\(translations.map { $0 != nil })|\(showTranslations)|\(annotationVersion)"
        if context.coordinator.key != key {
            context.coordinator.key = key
            view.renderer = MultipleAlignmentRenderer(alignment: alignment, translations: translations, showTranslations: showTranslations, threeLetter: threeLetter, dots: dots)
        } else if var renderer = view.renderer, renderer.threeLetter != threeLetter || renderer.dots != dots {
            renderer.threeLetter = threeLetter; renderer.dots = dots
            view.renderer = renderer
        }
        view.grid.onSelect = onSelect; view.names.onSelectRow = onSelectRow
        if view.grid.selection != selection || view.grid.selectedRow != selectedRow {
            view.grid.update(selection: selection, selectedRow: selectedRow)
        }
        view.ruler.selection = selection; view.names.selectedRow = selectedRow
        if context.coordinator.token != navigationToken {
            context.coordinator.token = navigationToken
            if let target { DispatchQueue.main.async { view.layoutSubtreeIfNeeded(); view.reveal(target, row: selectedRow) } }
        }
    }
}
