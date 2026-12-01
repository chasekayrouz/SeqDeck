import AppKit
import SwiftUI
import SeqDeckCore

/// The Edit DNA sequence view. Every row has the same height, so layout is arithmetic:
/// a keystroke splices the draft, updates the document height and repaints only the visible
/// rows. Features come from the live transform and are drawn as thin, labelled bars; while a
/// new transform is pending they follow the edits approximately and are dimmed.
struct DNADraftCanvas: NSViewRepresentable {
    let session: DNADraftSession
    var options = SequenceDisplayOptions()
    /// Feature IDs hidden in this tab (types or single features); drawing only.
    var hidden: Set<String> = []
    var focusRequest = 0
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = DraftScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        let view = DNADraftView()
        scroll.documentView = view
        view.attach(session)
        updateNSView(scroll, context: context)
        DispatchQueue.main.async { [weak view] in guard let view else { return }; view.window?.makeFirstResponder(view); view.revealCaret() }
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? DNADraftView else { return }
        if view.session !== session { view.attach(session) }
        view.apply(options, hidden: hidden)
        if view.focusRequest != focusRequest {
            view.focusRequest = focusRequest
            DispatchQueue.main.async { [weak view] in guard let view else { return }; view.window?.makeFirstResponder(view) }
        }
    }
    final class DraftScrollView: NSScrollView {
        override func layout() {
            super.layout()
            (documentView as? DNADraftView)?.fit(width: contentSize.width)
        }
    }
}

final class DNADraftView: NSView, NSMenuItemValidation {
    private(set) weak var session: DNADraftSession?
    var focusRequest = 0
    private var options = SequenceDisplayOptions()
    // Geometry (same typography as the sequence view).
    private var baseFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .medium)
    private let numberFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    private let rulerFont = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
    private let labelFont = NSFont.systemFont(ofSize: 9.5, weight: .medium)
    private var glyphAdvance: CGFloat = ("M" as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .medium)]).width
    private var strand: CGFloat = 19
    private let left: CGFloat = 62, top: CGFloat = 12, laneHeight: CGFloat = 14, maxLanes = 8
    private(set) var columns = 60
    private var baseWidth: CGFloat = 9
    private var lanes = 0
    private var rowHeight: CGFloat = 60
    // Features laid out once per live plan: lane per feature and segments in draft coordinates.
    private struct Piece { let feature: Int; let range: Range<Int>; let strand: Strand; let partialLower: Bool; let partialUpper: Bool; let last: Bool }
    private var features: [SequenceFeature] = []
    private var featureLanes: [Int] = []
    private var pieces: [Piece] = []
    private var featuresCurrent = true
    private var hiddenFeatureIDs = Set<String>()
    private var laneGeneration = -1
    private var dragging = false

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    private var bases: [UInt8] { session?.buffer.bases ?? [] }

    func attach(_ session: DNADraftSession) {
        self.session = session
        session.onChange = { [weak self] change in self?.draftChanged(change) }
        relayoutFeatures(); updateHeight(); needsDisplay = true
        setAccessibilityElement(true); setAccessibilityRole(.textArea)
        setAccessibilityLabel("DNA sequence editor for \(session.recordName)")
    }

    func apply(_ options: SequenceDisplayOptions, hidden: Set<String> = []) {
        if hidden != hiddenFeatureIDs {
            hiddenFeatureIDs = hidden; laneGeneration = -1
            relayoutFeatures(); updateHeight(); needsDisplay = true
        }
        guard options != self.options else { return }
        let zoomChanged = options.zoom != self.options.zoom
        self.options = options
        if zoomChanged {
            let z = CGFloat(min(max(options.zoom, ViewSetting.zoomRange.lowerBound), ViewSetting.zoomRange.upperBound))
            baseFont = NSFont.monospacedSystemFont(ofSize: (13 * z).rounded(), weight: .medium)
            strand = (19 * z).rounded()
        }
        glyphAdvance = ("M" as NSString).size(withAttributes: [.font: baseFont]).width
        fit(width: max(320, enclosingScrollView?.contentSize.width ?? frame.width), force: true)
    }

    // MARK: Layout

    private var basesHeight: CGFloat { options.showComplement ? strand * 2 : strand }
    private var featureBand: CGFloat { lanes == 0 ? 0 : CGFloat(lanes) * laneHeight + 4 }
    private var rowCount: Int { max(1, (bases.count + columns - 1) / columns) }
    private func rowY(_ row: Int) -> CGFloat { top + CGFloat(row) * rowHeight }
    private func baseY(_ row: Int) -> CGFloat { rowY(row) + 14 + featureBand }
    private func x(_ column: Int) -> CGFloat { left + CGFloat(column) * baseWidth }

    func fit(width: CGFloat, force: Bool = false) {
        guard width > 100, force || abs(frame.width - width) > 0.5 else { return }
        let caretRow = rowFor(bond: session?.buffer.caret ?? 0)
        let wasVisible = caretRect(row: caretRow).intersects(visibleRect)
        let fitting = max(1, Int((width - left - 24) / max(9, glyphAdvance + 2)))
        columns = fitting >= 10 ? fitting / 10 * 10 : fitting
        baseWidth = (width - left - 24) / CGFloat(columns)
        rowHeight = 14 + featureBand + basesHeight + (options.showRuler ? 30 : 14)
        frame.size.width = width
        updateHeight()
        needsDisplay = true
        if wasVisible { revealCaret() }
    }
    private func updateHeight() {
        let height = max(top + CGFloat(rowCount) * rowHeight + 20, enclosingScrollView?.contentSize.height ?? 0)
        if abs(frame.height - height) > 0.5 { frame.size.height = height }
    }

    /// Lanes are assigned once per live plan (greedy over all pieces of each feature).
    private func relayoutFeatures() {
        guard let session else { return }
        let display = session.displayFeatures()
        featuresCurrent = display.current
        if laneGeneration != session.liveGeneration {
            laneGeneration = session.liveGeneration
            features = hiddenFeatureIDs.isEmpty ? display.features : display.features.filter { !hiddenFeatureIDs.contains($0.id) }
            // Greedy lanes over every piece of each feature; features past the last lane share it.
            var occupied = [[Range<Int>]](), assigned = [Int]()
            for feature in features {
                let ranges = feature.location.segments.map(\.range).filter { !$0.isEmpty }
                var lane = occupied.firstIndex { used in !used.contains { u in ranges.contains { u.overlaps($0) } } } ?? occupied.count
                if lane == maxLanes { lane = maxLanes - 1 } else if lane == occupied.count { occupied.append([]) }
                occupied[lane] += ranges
                assigned.append(lane)
            }
            featureLanes = assigned
            if occupied.count != lanes { lanes = occupied.count; rowHeight = 14 + featureBand + basesHeight + (options.showRuler ? 30 : 14) }
        }
        // Bound provisional layout work during a long key repeat or a burst of edits.
        // The next complete plan restores the lanes in exact coordinates.
        if display.pending.count > 100_000 / max(1, features.count) {
            pieces = []
        } else {
            rebuildPieces(pending: display.pending)
        }
    }
    /// Pieces in draft coordinates: the plan's coordinates moved through later edits.
    private func rebuildPieces(pending: [(start: Int, end: Int, count: Int)]) {
        var result = [Piece]()
        for (index, feature) in features.enumerated() {
            let segments = feature.location.segments
            for (offset, segment) in segments.enumerated() {
                guard let range = Self.follow(segment.range, through: pending) else { continue }
                result.append(Piece(feature: index, range: range, strand: segment.strand, partialLower: segment.partialLower,
                                    partialUpper: segment.partialUpper, last: offset == segments.count - 1))
            }
        }
        pieces = result.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }
    /// Display-only approximation of ADR 0002 for edits not yet planned: bases after an edit shift,
    /// a boundary insertion does not extend, and a deletion trims. The live plan replaces it.
    static func follow(_ range: Range<Int>, through edits: [(start: Int, end: Int, count: Int)]) -> Range<Int>? {
        var s = range.lowerBound, e = range.upperBound
        for (a, b, m) in edits {
            let d = m - (b - a)
            s = s < a ? s : s >= b ? s + d : a
            e = e <= a ? e : e >= b ? e + d : a
            if s >= e { return nil }
        }
        return s..<e
    }

    private func draftChanged(_ change: DNADraftSession.Change) {
        if change != .caret { relayoutFeatures(); updateHeight() }
        needsDisplay = true
        // A feature update arriving later never scrolls away from where the user is looking.
        if change != .features { revealCaret() }
    }

    // MARK: Geometry helpers

    private func rowFor(bond: Int) -> Int { min(rowCount - 1, max(0, bond / max(1, columns))) }
    /// A bond's row and column; a bond at a row end is drawn at the end of that row.
    private func position(bond: Int) -> (row: Int, column: Int) {
        let n = bases.count
        var row = rowFor(bond: bond)
        if bond == n && n > 0 && n % columns == 0 { row = rowCount - 1 }
        return (row, bond - row * columns)
    }
    private func caretRect(row: Int) -> CGRect {
        let caret = session?.buffer.caret ?? 0
        let column = caret - row * columns
        return CGRect(x: x(column) - 1, y: baseY(row) - 4, width: 2, height: basesHeight + 8)
    }
    func revealCaret() {
        guard let caret = session?.buffer.caret, rowHeight > 0 else { return }
        let place = position(bond: caret)
        scrollToVisible(CGRect(x: 0, y: rowY(place.row), width: 10, height: rowHeight).insetBy(dx: 0, dy: -8))
    }
    /// The bond nearest a point.
    private func bond(at point: NSPoint) -> Int {
        let n = bases.count
        let row = min(rowCount - 1, max(0, Int((point.y - top) / rowHeight)))
        let start = row * columns, count = min(columns, n - start)
        let column = min(max(0, Int(((point.x - left) / baseWidth).rounded())), count)
        return start + column
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill(); dirtyRect.fill()
        guard let session, !bases.isEmpty, let cg = NSGraphicsContext.current?.cgContext else { return }
        let first = max(0, Int((dirtyRect.minY - top) / rowHeight)), last = min(rowCount - 1, Int((dirtyRect.maxY - top) / rowHeight))
        guard first <= last else { return }
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let n = bases.count, buffer = session.buffer
        let visible = (first * columns)..<min(n, (last + 1) * columns)
        let visiblePieces = pieces.filter { $0.range.overlaps(visible) }
        let focused = window?.firstResponder === self && window?.isKeyWindow == true
        for row in first...last {
            let range = (row * columns)..<min(n, (row + 1) * columns)
            let by = baseY(row)
            // New bases, then the selection.
            NSColor.systemGreen.withAlphaComponent(dark ? 0.26 : 0.18).setFill()
            for r in buffer.marks.inserted where r.overlaps(range) {
                let lo = max(r.lowerBound, range.lowerBound), hi = min(r.upperBound, range.upperBound)
                CGRect(x: x(lo - range.lowerBound), y: by, width: CGFloat(hi - lo) * baseWidth, height: basesHeight).fill()
            }
            let selection = buffer.selection
            if !selection.isEmpty, selection.overlaps(range) {
                (focused ? NSColor.selectedTextBackgroundColor : NSColor.unemphasizedSelectedTextBackgroundColor).setFill()
                let lo = max(selection.lowerBound, range.lowerBound), hi = min(selection.upperBound, range.upperBound)
                CGRect(x: x(lo - range.lowerBound), y: by, width: CGFloat(hi - lo) * baseWidth, height: basesHeight).fill()
            }
            drawFeatures(visiblePieces, row: row, range: range, cg: cg, dark: dark)
            drawBases(range, row: row, selection: selection, focused: focused)
            // Bonds where bases were removed.
            NSColor.systemRed.setFill()
            for bond in buffer.marks.deletions where bond >= range.lowerBound && bond <= range.upperBound && !(bond == range.upperBound && range.upperBound < n) {
                let px = x(bond - range.lowerBound)
                cg.move(to: CGPoint(x: px, y: by - 1)); cg.addLine(to: CGPoint(x: px - 3.5, y: by - 7)); cg.addLine(to: CGPoint(x: px + 3.5, y: by - 7)); cg.closePath(); cg.fillPath()
            }
            if options.showRuler { drawRuler(range, row: row, cg: cg) }
        }
        // The caret, when there is no selection.
        if buffer.selection.isEmpty {
            let place = position(bond: buffer.caret)
            if place.row >= first && place.row <= last {
                (focused ? NSColor.controlAccentColor : NSColor.secondaryLabelColor).setFill()
                caretRect(row: place.row).fill()
            }
        }
    }

    private func drawFeatures(_ visible: [Piece], row: Int, range: Range<Int>, cg: CGContext, dark: Bool) {
        guard lanes > 0 else { return }
        let alpha: CGFloat = featuresCurrent ? 0.9 : 0.4
        for piece in visible where piece.range.overlaps(range) {
            let feature = features[piece.feature], lane = featureLanes[piece.feature]
            let lo = max(piece.range.lowerBound, range.lowerBound), hi = min(piece.range.upperBound, range.upperBound)
            let rect = CGRect(x: x(lo - range.lowerBound), y: rowY(row) + 12 + CGFloat(lane) * laneHeight, width: max(3, CGFloat(hi - lo) * baseWidth), height: laneHeight - 3)
            let color = VisualizationStyle.color(feature, type: feature.type, dark: dark, strand: piece.strand).withAlphaComponent(alpha)
            let ends = VisualizationStyle.ends(strand: piece.strand, directional: VisualizationStyle.isDirectional(feature),
                                               startsHere: lo == piece.range.lowerBound, endsHere: hi == piece.range.upperBound,
                                               partialLower: piece.partialLower, partialUpper: piece.partialUpper, finalPiece: piece.last)
            cg.addPath(VisualizationStyle.glyph(rect, ends: ends).cgPath)
            cg.setFillColor(color.cgColor); cg.fillPath()
            if rect.width > 30 {
                let label = VisualizationStyle.fitted(feature.displayLabel, width: rect.width - 12, size: 9.5)
                (label as NSString).draw(in: rect.insetBy(dx: 6, dy: -0.5), withAttributes: [
                    .font: labelFont, .foregroundColor: VisualizationStyle.labelColor(on: color).withAlphaComponent(featuresCurrent ? 1 : 0.6)])
            }
        }
    }

    private func drawBases(_ range: Range<Int>, row: Int, selection: Range<Int>, focused: Bool) {
        let slice = bases[range], by = baseY(row)
        let kern = baseWidth - glyphAdvance, origin = x(0) + (baseWidth - glyphAdvance) / 2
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
            if focused, !selection.isEmpty, selection.overlaps(range) {
                let lo = max(selection.lowerBound, range.lowerBound), hi = min(selection.upperBound, range.upperBound)
                text.addAttribute(.foregroundColor, value: NSColor.selectedTextColor, range: NSRange(location: lo - range.lowerBound, length: hi - lo))
            }
            text.draw(at: CGPoint(x: origin, y: by + (complement ? strand : 0) + (strand - baseFont.boundingRectForFont.height) / 2))
        }
        ("\(range.lowerBound + 1)" as NSString).draw(in: CGRect(x: 4, y: by + (strand - 16) / 2, width: left - 15, height: 18),
            withAttributes: [.font: numberFont, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: Self.right])
    }

    private func drawRuler(_ range: Range<Int>, row: Int, cg: CGContext) {
        let y = baseY(row) + basesHeight + 5
        cg.setStrokeColor(NSColor.separatorColor.cgColor); cg.setLineWidth(0.7)
        cg.move(to: CGPoint(x: left, y: y)); cg.addLine(to: CGPoint(x: x(range.count), y: y)); cg.strokePath()
        for coordinate in stride(from: ((range.lowerBound / 10) + 1) * 10, through: range.upperBound, by: 10) {
            let px = x(coordinate - range.lowerBound) - baseWidth / 2
            cg.move(to: CGPoint(x: px, y: y)); cg.addLine(to: CGPoint(x: px, y: y + 4)); cg.strokePath()
            ("\(coordinate)" as NSString).draw(in: CGRect(x: px - 22, y: y + 6, width: 44, height: 15),
                withAttributes: [.font: rulerFont, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: Self.center])
        }
    }
    private static let right: NSParagraphStyle = { let style = NSMutableParagraphStyle(); style.alignment = .right; return style }()
    private static let center: NSParagraphStyle = { let style = NSMutableParagraphStyle(); style.alignment = .center; return style }()

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let session else { return }
        let target = bond(at: convert(event.locationInWindow, from: nil))
        if event.clickCount == 2 {
            // A double click selects the row's ten-base group.
            let group = target / 10 * 10
            session.select(group..<min(bases.count, group + 10))
        } else {
            session.moveCaret(to: target, extending: event.modifierFlags.contains(.shift))
        }
        dragging = true
    }
    override func mouseDragged(with event: NSEvent) {
        guard dragging, let session else { return }
        session.moveCaret(to: bond(at: convert(event.locationInWindow, from: nil)), extending: true)
        autoscroll(with: event)
    }
    override func mouseUp(with event: NSEvent) { dragging = false }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        guard let session else { return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let shift = flags.contains(.shift), command = flags.contains(.command), option = flags.contains(.option)
        // Read values only: holding a copy of the buffer would make the next splice copy the DNA.
        let caret = session.buffer.caret, selection = session.buffer.selection, n = session.buffer.bases.count
        func move(_ bond: Int) { session.moveCaret(to: bond, extending: shift) }
        switch event.keyCode {
        case 51: session.edit { try $0.deleteBackward() }; return
        case 117: session.edit { try $0.deleteForward() }; return
        case 123: // ←
            if command { move(position(bond: caret).row * columns) }
            else if !shift && !selection.isEmpty { move(selection.lowerBound) }
            else { move(caret - (option ? 10 : 1)) }
            return
        case 124: // →
            if command { move(min(n, (position(bond: caret).row + 1) * columns)) }
            else if !shift && !selection.isEmpty { move(selection.upperBound) }
            else { move(caret + (option ? 10 : 1)) }
            return
        case 126: move(command ? 0 : caret - columns); return // ↑
        case 125: move(command ? n : min(n, caret + columns)); return // ↓
        case 115: move(0); return // Home
        case 119: move(n); return // End
        case 116: scroll(NSPoint(x: 0, y: max(0, visibleRect.minY - visibleRect.height + 40))); return
        case 121: scroll(NSPoint(x: 0, y: min(max(0, frame.height - visibleRect.height), visibleRect.maxY - 40))); return
        case 53: session.moveCaret(to: caret); return // Esc collapses the selection
        case 36, 76: session.refuse("Type DNA letters (ACGT or IUPAC codes). Return does nothing while editing DNA."); return
        default: break
        }
        guard !command, !option, !flags.contains(.control), let characters = event.charactersIgnoringModifiers, characters.count == 1,
              let character = characters.unicodeScalars.first, character.isASCII, character.value >= 32 else {
            super.keyDown(with: event); return
        }
        let upper = UInt8(character.value) & ~0x20
        if DNADraftBuffer.alphabet.contains(upper), (65...90).contains(upper) {
            session.edit { try $0.insert([upper], kind: .typing) }
        } else if upper == UInt8(ascii: "U") {
            session.refuse("U is RNA. Type T; SeqDeck stores DNA and never converts letters.")
        } else if character == " " {
            session.refuse("Spaces are not part of DNA. Type ACGT or IUPAC letters.")
        } else {
            session.refuse("‘\(characters)’ is not a DNA letter. Type ACGT or IUPAC codes (RYSWKMBDHVN).")
        }
    }

    // MARK: Edit menu (copy, cut, paste, select all)

    private var selectedText: String? {
        guard let selection = session?.buffer.selection, !selection.isEmpty else { return nil }
        return String(decoding: bases[selection], as: UTF8.self)
    }
    @objc func copy(_ sender: Any?) {
        guard let text = selectedText else { NSSound.beep(); return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
    }
    @objc func copyReverseComplement(_ sender: Any?) {
        guard let text = selectedText else { NSSound.beep(); return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(String(decoding: DNAAlphabet.reverseComplement(Array(text.utf8)), as: UTF8.self), forType: .string)
    }
    @objc func cut(_ sender: Any?) {
        guard let text = selectedText, let session else { NSSound.beep(); return }
        if session.edit({ try $0.cut() }) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }
    }
    @objc func paste(_ sender: Any?) {
        guard let session, let text = NSPasteboard.general.string(forType: .string) else { NSSound.beep(); return }
        let cleaned: DNAText.Cleaned
        do { cleaned = try DNAText.clean(text) } catch {
            NSSound.beep()
            let alert = NSAlert()
            alert.messageText = "The clipboard is not plain DNA"
            alert.informativeText = error.localizedDescription + " Paste in Edit DNA takes IUPAC letters; spaces, line breaks and digits (such as GenBank line numbers) are removed."
            if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
            return
        }
        guard !cleaned.bases.isEmpty else { session.refuse("The clipboard contains no DNA letters."); return }
        if session.edit({ try $0.insert(Array(cleaned.bases.utf8), kind: .paste) }) {
            var removed = [String]()
            if cleaned.removedWhitespace > 0 { removed.append("\(cleaned.removedWhitespace.formatted()) space\(cleaned.removedWhitespace == 1 ? "" : "s") or line breaks") }
            if cleaned.removedDigits > 0 { removed.append("\(cleaned.removedDigits.formatted()) digit\(cleaned.removedDigits == 1 ? "" : "s")") }
            session.show("Pasted \(cleaned.bases.utf8.count.formatted()) bp" + (removed.isEmpty ? "" : " · removed " + removed.joined(separator: " and ")))
        }
    }
    @objc override func selectAll(_ sender: Any?) { session?.select(0..<bases.count) }
    @objc func delete(_ sender: Any?) { session?.edit { try $0.deleteBackward() } }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)), #selector(cut(_:)), #selector(delete(_:)), #selector(copyReverseComplement(_:)): return selectedText != nil
        case #selector(paste(_:)): return NSPasteboard.general.string(forType: .string) != nil
        case #selector(selectAll(_:)): return !bases.isEmpty
        default: return true
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        for (title, action) in [("Cut", #selector(cut(_:))), ("Copy", #selector(copy(_:))), ("Paste", #selector(paste(_:))), ("Select All", #selector(selectAll(_:)))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: ""); item.target = self; menu.addItem(item)
        }
        return menu
    }
}
