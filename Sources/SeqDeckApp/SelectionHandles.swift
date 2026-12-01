import AppKit
import SwiftUI
import SeqDeckCore

/// Selection handles and feature-boundary drags on the sequence canvas. Hit testing looks
/// at two bonds only, so pointer moves stay O(1) and allocate nothing.
final class CanvasDirectState {
    enum Zone: Equatable { case none, selection(EndpointDrag.End), boundary(EndpointDrag.End), blocked(String) }
    var editing = DirectEditing()
    var drag: DirectDrag?
    var zone = Zone.none
    /// Latest drag location in window coordinates; autoscroll re-reads it after scrolling.
    var pointer = NSPoint.zero
    var timer: Timer?
    var speed: CGFloat = 0
    /// Resize facts for the selected feature, recomputed only when it or its location changes.
    var factsFeatureID = ""
    var factsLocation = ""
    var region: SequenceRegion?
    var blocker: String?
    deinit { timer?.invalidate() }
}

extension NucleotideView {
    private static let knob: CGFloat = 4

    func configureDirect(_ editing: DirectEditing) {
        let changed = directState.editing.boundaries != editing.boundaries || (directState.editing.onSelectionDrag == nil) != (editing.onSelectionDrag == nil)
        directState.editing = editing
        guard changed else { return }
        if !editing.boundaries, case .boundary? = directState.drag?.kind { _ = cancelDirectDrag() }
        needsDisplay = true
    }

    /// The selected feature in boundary mode: its draggable region, or why it has none.
    private func boundaryTarget() -> (feature: SequenceFeature, region: SequenceRegion?, blocker: String?)? {
        guard directState.editing.boundaries, let feature = directFeature else { return nil }
        if directState.factsFeatureID != feature.id || directState.factsLocation != feature.rawLocation {
            let topology: Topology = directCircular ? .circular : .linear
            directState.factsFeatureID = feature.id; directState.factsLocation = feature.rawLocation
            directState.region = AnnotationForms.resizableRegion(feature, length: directLength, topology: topology)?.region
            directState.blocker = AnnotationForms.resizeBlocker(feature, length: directLength, topology: topology)
        }
        return (feature, directState.region, directState.blocker)
    }
    /// The selection that carries handles. A single clicked base has none; boundary mode
    /// replaces a selected feature's handles with its resize grips.
    private var handleSelection: SequenceRegion? {
        guard directState.editing.onSelectionDrag != nil, !(directState.editing.boundaries && directSelectionIsFeature),
              let region = directSelection, region.count > 1 else { return nil }
        return region
    }
    private func handleBond(_ region: SequenceRegion, _ end: EndpointDrag.End) -> (bond: Int, x: CGFloat, top: CGFloat, row: Int)? {
        let bond = end == .start ? region.start : region.endInclusive + 1
        return directBond(bond, closing: end == .end).map { (bond, $0.x, $0.top, $0.row) }
    }
    private func boundaryBar(_ id: String, _ handle: (bond: Int, x: CGFloat, top: CGFloat, row: Int), _ end: EndpointDrag.End) -> CGRect? {
        directTrack(id, row: handle.row, base: end == .start ? handle.bond : handle.bond - 1)
    }
    private func directZone(at p: NSPoint) -> CanvasDirectState.Zone {
        if let target = boundaryTarget() {
            if let region = target.region {
                for end in [EndpointDrag.End.end, .start] {
                    guard let h = handleBond(region, end), let bar = boundaryBar(target.feature.id, h, end) else { continue }
                    if abs(p.x - h.x) <= 6, p.y >= bar.minY - 4, p.y <= bar.maxY + 4 { return .boundary(end) }
                }
            } else if let reason = target.blocker, let row = directRow(at: p), let base = directBase(at: p),
                      let bar = directTrack(target.feature.id, row: row, base: base), bar.insetBy(dx: -2, dy: -2).contains(p) {
                return .blocked(reason)
            }
        }
        if let region = handleSelection {
            let k = Self.knob, height = directStrandsHeight
            for end in [EndpointDrag.End.end, .start] {
                guard let h = handleBond(region, end), abs(p.x - h.x) <= 5 else { continue }
                let top = end == .start ? h.top - 2 * k - 3 : h.top - 1, bottom = end == .start ? h.top + height + 1 : h.top + height + 2 * k + 3
                if p.y >= top && p.y <= bottom { return .selection(end) }
            }
        }
        return .none
    }

    // MARK: Hover and cursor
    /// Sets the cursor and status for a handle under the pointer; true while over one.
    func directHover(at point: NSPoint) -> Bool {
        guard directState.drag == nil else { return true }
        let zone = directZone(at: point), previous = directState.zone
        directState.zone = zone
        switch zone {
        case .none:
            if previous != .none { NSCursor.arrow.set(); directState.editing.hover?.set(nil) }
            return false
        case .selection, .boundary:
            if previous != zone {
                NSCursor.resizeLeftRight.set()
                if case .boundary = zone { directState.editing.hover?.set("Drag to resize “\(directFeature?.displayLabel ?? "feature")” · one undoable change") }
                else { directState.editing.hover?.set("Drag to adjust the selection") }
            }
            return true
        case .blocked(let reason):
            if previous != zone { NSCursor.operationNotAllowed.set(); directState.editing.hover?.set("Can't resize: " + reason) }
            return true
        }
    }
    func directHoverEnded() {
        guard directState.drag == nil, directState.zone != .none else { return }
        directState.zone = .none; NSCursor.arrow.set()
    }

    // MARK: Dragging
    /// Starts a handle or boundary drag at mouse-down; false leaves the click to the canvas.
    func beginDirectDrag(at point: NSPoint, event: NSEvent) -> Bool {
        if directState.drag != nil { _ = cancelDirectDrag() } // a lost mouse-up never leaves a drag running
        guard event.clickCount == 1, event.modifierFlags.intersection([.shift, .control, .command]).isEmpty else { return false }
        let kind: DirectDrag.Kind, region: SequenceRegion, end: EndpointDrag.End
        switch directZone(at: point) {
        case .boundary(let e):
            guard let target = boundaryTarget(), let r = target.region else { return false }
            kind = .boundary(target.feature.id); region = r; end = e
        case .selection(let e):
            guard let r = handleSelection else { return false }
            kind = .selection; region = r; end = e
        default: return false
        }
        guard let h = handleBond(region, end) else { return false }
        directState.drag = DirectDrag(kind: kind, drag: EndpointDrag(region: region, moving: end, circular: directCircular, allowsCrossing: kind == .selection),
                                      original: region, grab: point.x - h.x)
        directState.pointer = event.locationInWindow
        NSCursor.resizeLeftRight.set()
        showDirectReadout()
        needsDisplay = true
        return true
    }
    func continueDirectDrag(_ event: NSEvent) -> Bool {
        guard directState.drag != nil else { return false }
        directState.pointer = event.locationInWindow
        applyDirectDrag()
        updateDirectAutoscroll()
        return true
    }
    /// Mouse-up: a boundary drag that moved commits once; one that returned does nothing.
    func endDirectDrag() {
        guard let drag = directState.drag else { return }
        stopDirectAutoscroll()
        directState.drag = nil
        directState.editing.hover?.set(nil)
        if case .boundary(let id) = drag.kind, drag.region != drag.original { directState.editing.onResize?(id, drag.region) }
        NSCursor.arrow.set(); directState.zone = .none
        _ = directHover(at: convert(directState.pointer, from: nil))
        needsDisplay = true
    }
    /// Esc during a drag restores the selection or discards the resize preview.
    func cancelDirectDrag() -> Bool {
        guard let drag = directState.drag else { return false }
        stopDirectAutoscroll()
        directState.drag = nil; directState.zone = .none; NSCursor.arrow.set()
        if drag.kind == .selection, drag.region != drag.original { directState.editing.onSelectionDrag?(drag.original, drag.drag.anchor) }
        directState.editing.hover?.set(drag.kind == .selection ? "Selection drag cancelled" : "Resize cancelled · nothing changed")
        needsDisplay = true
        return true
    }
    private func applyDirectDrag() {
        guard var current = directState.drag else { return }
        let p = convert(directState.pointer, from: nil), half = directBaseWidth / 2
        // The grabbed bond follows the pointer; the base beside it on the moving side is the new end.
        let x = p.x - current.grab + (current.drag.movingEnd == .start ? half : -half)
        guard let base = directBase(at: NSPoint(x: x, y: p.y)) else { return }
        let before = current.region
        let region = current.drag.move(to: base)
        directState.drag = current
        guard region != before else { return }
        if current.kind == .selection { directState.editing.onSelectionDrag?(region, current.drag.anchor) }
        showDirectReadout()
        needsDisplay = true
    }
    private func showDirectReadout() {
        guard let drag = directState.drag else { return }
        directState.editing.hover?.set(drag.kind == .selection ? DirectReadout.selection(drag.region) : DirectReadout.resize(directFeature, drag: drag))
    }

    // MARK: Autoscroll
    /// Scrolls while the pointer is near or past the top or bottom edge, faster further out.
    private func updateDirectAutoscroll() {
        let p = convert(directState.pointer, from: nil), visible = visibleRect, margin: CGFloat = 20
        let overshoot = p.y < visible.minY + margin ? p.y - (visible.minY + margin) : p.y > visible.maxY - margin ? p.y - (visible.maxY - margin) : 0
        directState.speed = max(-48, min(48, overshoot * 0.6))
        if directState.speed == 0 { stopDirectAutoscroll(); return }
        guard directState.timer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.directAutoscrollTick() } }
        RunLoop.main.add(timer, forMode: .common)
        directState.timer = timer
    }
    private func directAutoscrollTick() {
        guard directState.drag != nil else { stopDirectAutoscroll(); return }
        let visible = visibleRect
        let y = min(max(0, visible.minY + directState.speed), max(0, frame.height - visible.height))
        guard abs(y - visible.minY) > 0.1 else { return }
        scroll(NSPoint(x: visible.minX, y: y))
        applyDirectDrag()
    }
    private func stopDirectAutoscroll() { directState.timer?.invalidate(); directState.timer = nil; directState.speed = 0 }

    // MARK: Drawing
    func drawDirectManipulation(_ dirtyRect: NSRect) {
        guard directState.editing.onSelectionDrag != nil || directState.editing.boundaries else { return }
        let accent = NSColor.controlAccentColor
        let drag = directState.drag
        if let drag, case .boundary = drag.kind {
            drawBoundaryPreview(drag.region, dirtyRect: dirtyRect, color: accent)
        } else if let target = boundaryTarget(), let region = target.region {
            for end in [EndpointDrag.End.start, .end] {
                guard let h = handleBond(region, end), let bar = boundaryBar(target.feature.id, h, end) else { continue }
                drawGrip(x: h.x, top: bar.minY - 3, height: bar.height + 6, color: accent, dirtyRect: dirtyRect)
            }
        }
        if drag?.kind ?? .selection == .selection, let region = handleSelection {
            for end in [EndpointDrag.End.start, .end] {
                guard let h = handleBond(region, end) else { continue }
                drawHandle(x: h.x, top: h.top, end: end, color: accent, dirtyRect: dirtyRect)
            }
        }
        if let drag { drawDirectPill(drag, color: accent) }
    }
    /// A text-selection lollipop: a stem across the strands, a knob before the start or after the end.
    private func drawHandle(x: CGFloat, top: CGFloat, end: EndpointDrag.End, color: NSColor, dirtyRect: NSRect) {
        let k = Self.knob, height = directStrandsHeight
        let center = end == .start ? top - k - 1 : top + height + k + 1
        guard dirtyRect.intersects(NSRect(x: x - k - 1, y: min(top, center - k) - 1, width: 2 * k + 2, height: height + 2 * k + 4)) else { return }
        color.setFill(); NSRect(x: x - 1, y: top - 1, width: 2, height: height + 2).fill()
        let knob = NSBezierPath(ovalIn: NSRect(x: x - k, y: center - k, width: 2 * k, height: 2 * k))
        knob.fill(); NSColor.textBackgroundColor.setStroke(); knob.lineWidth = 1; knob.stroke()
    }
    /// A pill-shaped grip at a feature boundary (or at the previewed boundary).
    private func drawGrip(x: CGFloat, top: CGFloat, height: CGFloat, color: NSColor, dirtyRect: NSRect) {
        let rect = NSRect(x: x - 2.5, y: top, width: 5, height: height)
        guard dirtyRect.intersects(rect.insetBy(dx: -1, dy: -1)) else { return }
        let grip = NSBezierPath(roundedRect: rect, xRadius: 2.5, yRadius: 2.5)
        color.setFill(); grip.fill(); NSColor.textBackgroundColor.setStroke(); grip.lineWidth = 1; grip.stroke()
    }
    /// The extent a boundary drag would commit, drawn over the strands of visible rows.
    private func drawBoundaryPreview(_ region: SequenceRegion, dirtyRect: NSRect, color: NSColor) {
        let height = directStrandsHeight
        let outline = NSBezierPath(); outline.lineWidth = 1; outline.setLineDash([4, 3], count: 2, phase: 0)
        for row in directRows(in: dirtyRect) {
            for range in region.ranges {
                let lower = max(range.lowerBound, row.range.lowerBound), upper = min(range.upperBound, row.range.upperBound)
                guard lower < upper else { continue }
                let rect = NSRect(x: directX(lower - row.range.lowerBound), y: row.top - 2, width: directX(upper - row.range.lowerBound) - directX(lower - row.range.lowerBound), height: height + 4)
                color.withAlphaComponent(0.16).setFill(); rect.fill()
                outline.appendRect(rect)
            }
        }
        color.setStroke(); outline.stroke()
        for end in [EndpointDrag.End.start, .end] {
            guard let h = handleBond(region, end) else { continue }
            drawGrip(x: h.x, top: h.top - 5, height: height + 10, color: color, dirtyRect: dirtyRect)
        }
    }
    private func drawDirectPill(_ drag: DirectDrag, color: NSColor) {
        guard let h = handleBond(drag.region, drag.drag.movingEnd) else { return }
        let text = DirectReadout.span(drag.region) as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.white]
        let size = text.size(withAttributes: attributes), visible = visibleRect.insetBy(dx: 4, dy: 4)
        var rect = NSRect(x: h.x - size.width / 2 - 7, y: h.top - size.height - 18, width: size.width + 14, height: size.height + 4)
        rect.origin.x = min(max(rect.minX, visible.minX), max(visible.minX, visible.maxX - rect.width))
        rect.origin.y = max(rect.minY, visible.minY)
        color.setFill(); NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
        text.draw(at: NSPoint(x: rect.minX + 7, y: rect.minY + 2), withAttributes: attributes)
    }
}

// MARK: - Maps

/// Bond geometry on the Linear Map axis or the Plasmid Map ring. Positive `offset`
/// points away from the molecule's inside: up on the axis, outward on the ring.
struct MapEndpointGeometry {
    let linear: Bool
    let x0: CGFloat, x1: CGFloat, axisY: CGFloat
    let center: CGPoint, radius: CGFloat
    let length: Int
    let circular: Bool
    func point(bond: Double, offset: CGFloat) -> CGPoint {
        let n = Double(max(1, length))
        if linear { return CGPoint(x: x0 + CGFloat(bond / n) * (x1 - x0), y: axisY - offset) }
        let angle = bond / n * 2 * .pi, r = radius + offset
        return CGPoint(x: center.x + CGFloat(sin(angle)) * r, y: center.y - CGFloat(cos(angle)) * r)
    }
    /// Fractional bond under the pointer.
    func bond(at p: CGPoint) -> Double {
        if linear { return Double((p.x - x0) / max(1, x1 - x0)) * Double(length) }
        var angle = atan2(Double(p.x - center.x), Double(center.y - p.y))
        if angle < 0 { angle += 2 * .pi }
        return angle / (2 * .pi) * Double(length)
    }
    func bond(of region: SequenceRegion, _ end: EndpointDrag.End) -> Int { end == .start ? region.start : region.endInclusive + 1 }
    /// Knob centers: before the start (outside), after the end (inside).
    func knob(_ bond: Int, _ end: EndpointDrag.End) -> CGPoint { point(bond: Double(bond), offset: end == .start ? 14 : -14) }
    func hits(_ p: CGPoint, bond: Int, end: EndpointDrag.End) -> Bool {
        let k = knob(bond, end)
        if hypot(p.x - k.x, p.y - k.y) <= 7 { return true }
        let a = point(bond: Double(bond), offset: -10), b = point(bond: Double(bond), offset: 10)
        let dx = b.x - a.x, dy = b.y - a.y, t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / max(0.001, dx * dx + dy * dy)))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy)) <= 5
    }
    func arc(_ range: Range<Int>, offset: CGFloat) -> Path {
        var path = Path()
        let steps = max(2, Int(Double(range.count) / Double(max(1, length)) * 2 * .pi * Double(radius) / 3))
        for i in 0...steps {
            let p = point(bond: Double(range.lowerBound) + Double(range.count) * Double(i) / Double(steps), offset: offset)
            if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        return path
    }
}

/// Map drag bookkeeping that must not re-render the map (cursor, Esc monitor).
final class MapDirectBox {
    /// Identifies the current gesture, so one cancelled without `onEnded` cannot leak state.
    var gestureStart: CGPoint?
    var decided = false
    var cancelled = false
    var hovering = false
    var monitor: Any?
    var cancel: (() -> Void)?
    var factsFeatureID = ""
    var factsVersionID = ""
    var region: SequenceRegion?
    func stopMonitoring() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil; cancel = nil
    }
    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
}

extension MoleculeMapView {
    func directEditing(_ value: DirectEditing) -> MoleculeMapView { var copy = self; copy.direct = value; return copy }

    /// The selected feature's region in boundary mode, otherwise the contiguous selection.
    private func directTarget() -> (kind: DirectDrag.Kind, region: SequenceRegion)? {
        if direct.boundaries, let id = selectedFeatureID {
            if directBox.factsFeatureID != id || directBox.factsVersionID != record.versionID {
                directBox.factsFeatureID = id; directBox.factsVersionID = record.versionID
                directBox.region = record.features.first { $0.id == id }.flatMap { AnnotationForms.resizableRegion($0, length: record.summary.length, topology: record.topology)?.region }
            }
            if let region = directBox.region, !hidden.contains(id) { return (.boundary(id), region) }
            if case .feature = selection?.source { return nil }
        }
        guard direct.onSelectionDrag != nil, let region = selection?.region, region.count > 1 else { return nil }
        return (.selection, region)
    }
    private func directZone(_ p: CGPoint, _ g: MapEndpointGeometry) -> (kind: DirectDrag.Kind, region: SequenceRegion, end: EndpointDrag.End)? {
        guard let target = directTarget() else { return nil }
        for end in [EndpointDrag.End.end, .start] where g.hits(p, bond: g.bond(of: target.region, end), end: end) { return (target.kind, target.region, end) }
        return nil
    }
    func directHover(_ phase: HoverPhase, geometry g: MapEndpointGeometry) {
        guard directDrag == nil else { return }
        var zone: (kind: DirectDrag.Kind, region: SequenceRegion, end: EndpointDrag.End)?
        if case .active(let p) = phase { zone = directZone(p, g) }
        guard (zone != nil) != directBox.hovering else { return }
        directBox.hovering = zone != nil
        (zone != nil ? NSCursor.resizeLeftRight : NSCursor.arrow).set()
        if let zone { direct.hover?.set(zone.kind == .selection ? "Drag to adjust the selection" : "Drag to resize the selected feature · one undoable change") }
        else { direct.hover?.set(nil) }
    }
    /// Starts or continues a handle drag; true when the gesture belongs to one.
    func directDragChanged(_ value: DragGesture.Value, geometry g: MapEndpointGeometry) -> Bool {
        if directBox.gestureStart != value.startLocation {
            directBox.gestureStart = value.startLocation; directBox.decided = false; directBox.cancelled = false; directBox.stopMonitoring()
            if directDrag != nil { directDrag = nil }
        }
        if directBox.cancelled { return true }
        let n = max(1, record.summary.length)
        if var current = directDrag {
            let bond = Int((g.bond(at: value.location) - Double(current.grab)).rounded())
            let base = current.drag.movingEnd == .start ? bond : bond - 1
            let before = current.region
            current.drag.move(to: g.circular ? (base % n + n) % n : base)
            directDrag = current
            guard current.region != before else { return true }
            if current.kind == .selection {
                direct.onSelectionDrag?(current.region, current.drag.anchor)
                direct.hover?.set(DirectReadout.selection(current.region))
            } else { direct.hover?.set(DirectReadout.resize(record.features.first { $0.id == selectedFeatureID }, drag: current)) }
            return true
        }
        guard !directBox.decided else { return false }
        directBox.decided = true
        guard !NSEvent.modifierFlags.contains(.shift), let zone = directZone(value.startLocation, g) else { return false }
        // Grab offset in bases, wrapped so a click just across the origin stays small.
        var grab = g.bond(at: value.startLocation) - Double(g.bond(of: zone.region, zone.end))
        if !g.linear { grab = grab.truncatingRemainder(dividingBy: Double(n)); if grab > Double(n) / 2 { grab -= Double(n) } else if grab < -Double(n) / 2 { grab += Double(n) } }
        directDrag = DirectDrag(kind: zone.kind, drag: EndpointDrag(region: zone.region, moving: zone.end, circular: g.circular, allowsCrossing: zone.kind == .selection),
                                original: zone.region, grab: CGFloat(grab))
        NSCursor.resizeLeftRight.set()
        let box = directBox, direct = self.direct, state = $directDrag
        box.cancel = {
            guard let drag = state.wrappedValue else { return }
            state.wrappedValue = nil; box.cancelled = true
            if drag.kind == .selection, drag.region != drag.original { direct.onSelectionDrag?(drag.original, drag.drag.anchor) }
            direct.hover?.set(drag.kind == .selection ? "Selection drag cancelled" : "Resize cancelled · nothing changed")
        }
        box.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53, let cancel = box.cancel else { return event }
            cancel(); return nil
        }
        return true
    }
    /// Gesture end: true when it belonged to a handle, so it is not also a click.
    func directDragEnded() -> Bool {
        defer { directBox.gestureStart = nil; directBox.decided = false; directBox.cancelled = false; directBox.stopMonitoring() }
        if directBox.cancelled || directDrag != nil { NSCursor.arrow.set(); directBox.hovering = false }
        if directBox.cancelled { return true }
        guard let drag = directDrag else { return false }
        directDrag = nil
        direct.hover?.set(nil)
        if case .boundary(let id) = drag.kind, drag.region != drag.original { direct.onResize?(id, drag.region) }
        return true
    }
    func drawDirect(context: inout GraphicsContext, geometry g: MapEndpointGeometry) {
        guard direct.onSelectionDrag != nil || direct.boundaries else { return }
        let accent = Color.accentColor
        func stem(_ bond: Int, width: CGFloat, reach: CGFloat) {
            var path = Path(); path.move(to: g.point(bond: Double(bond), offset: -reach)); path.addLine(to: g.point(bond: Double(bond), offset: reach))
            context.stroke(path, with: .color(Color(nsColor: .textBackgroundColor)), style: StrokeStyle(lineWidth: width + 2, lineCap: .round))
            context.stroke(path, with: .color(accent), style: StrokeStyle(lineWidth: width, lineCap: .round))
        }
        if let drag = directDrag, case .boundary = drag.kind {
            for range in drag.region.ranges {
                if g.linear {
                    let a = g.point(bond: Double(range.lowerBound), offset: 0), b = g.point(bond: Double(range.upperBound), offset: 0)
                    let rect = CGRect(x: a.x, y: a.y - 11, width: max(2, b.x - a.x), height: 22)
                    context.fill(Path(rect), with: .color(accent.opacity(0.16)))
                    context.stroke(Path(rect), with: .color(accent), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                } else { context.stroke(g.arc(range, offset: 0), with: .color(accent.opacity(0.35)), lineWidth: 16) }
            }
            for end in [EndpointDrag.End.start, .end] { stem(g.bond(of: drag.region, end), width: 5, reach: 13) }
            let text = "\(directLabel) · " + DirectReadout.span(drag.region)
            let width = VisualizationStyle.textWidth(text, size: 11, weight: .semibold) + 16
            let at = g.linear ? CGPoint(x: min(max(g.point(bond: Double(g.bond(of: drag.region, drag.drag.movingEnd)), offset: 0).x, g.x0 + width / 2), g.x1 - width / 2), y: g.axisY - 30)
                              : CGPoint(x: g.center.x, y: g.center.y - 34)
            context.fill(Path(roundedRect: CGRect(x: at.x - width / 2, y: at.y - 10, width: width, height: 20), cornerRadius: 10), with: .color(accent))
            context.draw(Text(text).font(.system(size: 11, weight: .semibold).monospacedDigit()).foregroundStyle(.white), at: at)
            return
        }
        guard let target = directTarget() else { return }
        for end in [EndpointDrag.End.start, .end] {
            let bond = g.bond(of: target.region, end)
            if target.kind == .selection {
                stem(bond, width: 2, reach: 10)
                let k = g.knob(bond, end)
                let knob = Path(ellipseIn: CGRect(x: k.x - 4.5, y: k.y - 4.5, width: 9, height: 9))
                context.fill(knob, with: .color(accent)); context.stroke(knob, with: .color(Color(nsColor: .textBackgroundColor)), lineWidth: 1)
            } else { stem(bond, width: 5, reach: 13) }
        }
    }
    private var directLabel: String {
        guard let id = selectedFeatureID, let feature = record.features.first(where: { $0.id == id }) else { return "Resize" }
        return "Resize “\(feature.displayLabel)”" + (feature.type == "CDS" ? " (translation re-derived)" : "")
    }
}

extension SequenceCanvas {
    func directEditing(_ value: DirectEditing) -> SequenceCanvas { var copy = self; copy.direct = value; return copy }
}
