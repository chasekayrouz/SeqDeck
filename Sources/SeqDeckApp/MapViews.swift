import SwiftUI
import SeqDeckCore

struct MoleculeMapView: View {
    let record: DNARecord
    let mode: SequenceViewMode
    let selectedFeatureID: String?
    let selectedBases: Range<Int>?
    var selection: SequenceSelection? = nil
    var motifCoverage: [Range<Int>] = []
    var motifGeneration: UUID? = nil
    var focusRequest = 0
    var navigationToken = 0
    var onBase: ((Int, Bool) -> Void)? = nil
    var onFeatureGesture: ((String, Bool) -> Void)? = nil
    var onRegion: ((SequenceRegion) -> Void)? = nil
    var onCopy: ((Bool) -> Void)? = nil
    var onSearchCommand: ((Int) -> Void)? = nil
    @State private var localFocus = 0
    @State private var dragStart: Int?
    @State private var lastAngle: Double?
    @State private var sweptAngle: Double = 0
    @State private var dragged = false
    // Direct manipulation (selection handles, boundary drags; SelectionHandles.swift)
    var direct = DirectEditing()
    @State var directDrag: DirectDrag?
    @State var directBox = MapDirectBox()
    let selectedFragment: DigestFragment?
    let sites: [RestrictionSite]
    let selectedSite: RestrictionSite?
    var uniqueEnzymes: Set<String> = []
    var hidden: Set<String> = []
    var options = MapDisplayOptions()
    /// Linear Map magnification; 1 fits the whole molecule.
    var zoom: Double = 1
    var gcPrefix: [Int]? = nil
    var composition: CompositionTrack? = nil
    let viewport: ViewportState
    var onEditFeature: ((String) -> Void)? = nil
    var onAction: ((CanvasAction) -> Void)? = nil
    var onExportLayout: ((MoleculeMapView, CGSize) -> Void)? = nil
    /// ORF arrows: a frame-lane band on the Linear Map, inner rings on the Plasmid Map (see `orfTrack(_:length:hover:)`).
    var orfTrack: ORFMapTrack? = nil
    /// Image export draws the plan for this viewport without scrolling or interaction.
    var exportViewport: CGSize? = nil
    let onFeature: (String) -> Void
    let onSite: (RestrictionSite) -> Void
    let onInterval: (Range<Int>) -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var geometry = GeometryCache()
    private var layout: MoleculeMapLayout {
        // Unmounted views may recreate lazy state on each read; use one cache for this lookup.
        let geometry = self.geometry
        if geometry.recordID != record.id || geometry.features != record.features || geometry.hidden != hidden || geometry.layout == nil {
            geometry.recordID = record.id; geometry.features = record.features; geometry.hidden = hidden
            geometry.byID = Dictionary(record.features.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            geometry.visible = hidden.isEmpty ? record.features : record.features.filter { !hidden.contains($0.id) }
            geometry.layout = MoleculeMapLayout(length: record.summary.length, topology: record.topology, features: geometry.visible)
            geometry.plan = nil
        }
        return geometry.layout!
    }
    private final class GeometryCache: ObservableObject {
        var recordID = ""
        var features: [SequenceFeature] = []
        var hidden: Set<String> = []
        var visible: [SequenceFeature] = []
        var byID: [String: SequenceFeature] = [:]
        var planKey = ""
        var layout: MoleculeMapLayout?
        var plan: Plan?
        var viewport = CGSize.zero
        var mode: SequenceViewMode = .sequence
        var siteIDs: [String] = []
        var unique: Set<String> = []
        var coverageGeneration: UUID?
        var coverageCount = -1
        var coverage: [Range<Int>] = []
    }
    @MainActor init(record: DNARecord, mode: SequenceViewMode, selectedFeatureID: String?, selectedBases: Range<Int>?,
         selection: SequenceSelection? = nil, motifCoverage: [Range<Int>] = [], motifGeneration: UUID? = nil, focusRequest: Int = 0, navigationToken: Int = 0,
         onBase: ((Int, Bool) -> Void)? = nil, onFeatureGesture: ((String, Bool) -> Void)? = nil,
         onRegion: ((SequenceRegion) -> Void)? = nil, onCopy: ((Bool) -> Void)? = nil, onSearchCommand: ((Int) -> Void)? = nil,
         selectedFragment: DigestFragment?, sites: [RestrictionSite], selectedSite: RestrictionSite?, uniqueEnzymes: Set<String> = [],
         hidden: Set<String> = [], options: MapDisplayOptions = MapDisplayOptions(), zoom: Double = 1, gcPrefix: [Int]? = nil,
         composition: CompositionTrack? = nil, viewport: ViewportState? = nil, onEditFeature: ((String) -> Void)? = nil, onAction: ((CanvasAction) -> Void)? = nil,
         onExportLayout: ((MoleculeMapView, CGSize) -> Void)? = nil, onFeature: @escaping (String) -> Void, onSite: @escaping (RestrictionSite) -> Void,
         onInterval: @escaping (Range<Int>) -> Void) {
        self.record = record; self.mode = mode; self.selectedFeatureID = selectedFeatureID
        self.selection = selection; self.motifCoverage = motifCoverage; self.motifGeneration = motifGeneration; self.focusRequest = focusRequest; self.navigationToken = navigationToken
        self.onBase = onBase; self.onFeatureGesture = onFeatureGesture; self.onRegion = onRegion; self.onCopy = onCopy; self.onSearchCommand = onSearchCommand
        self.selectedBases = selectedBases; self.selectedFragment = selectedFragment
        self.sites = sites; self.selectedSite = selectedSite; self.uniqueEnzymes = uniqueEnzymes
        self.hidden = hidden; self.options = options; self.zoom = zoom; self.gcPrefix = gcPrefix; self.composition = composition
        self.viewport = viewport ?? .inert; self.onEditFeature = onEditFeature; self.onAction = onAction; self.onExportLayout = onExportLayout
        self.onFeature = onFeature; self.onSite = onSite; self.onInterval = onInterval
    }
    private struct Shape { let segment: MapSegment; let path: Path; let center: CGPoint; let labelWidth: CGFloat; let angle: Double?; let radius: CGFloat }
    private struct Label { let text: String; let rect: CGRect; let anchor: CGPoint; let featureID: String?; let sites: [RestrictionSite] }
    private struct Marker { let featureID: String; let label: String; let point: CGPoint; let angle: Double? }
    private struct Connector { let path: Path; let ordered: Bool }
    private struct Plan {
        let size: CGSize; let center: CGPoint; let radius: CGFloat; let axisY: CGFloat; let titleY: CGFloat; let x0: CGFloat; let x1: CGFloat
        let shapes: [Shape]; let labels: [Label]
        var markers: [Marker] = []
        var connectors: [Connector] = []
        /// Radius inside the innermost feature ring; the center title only draws if it fits.
        var innerRadius: CGFloat = .infinity
        /// Linear Map composition tracks below the features.
        var gcBand: CGRect?
        var gcPath: Path?
        var repeatBand: CGRect?
        var orfBand: CGRect?
        var orfRing: ORFRing?
    }
    var body: some View {
        if let exportViewport { exportBody(exportViewport) } else { liveBody }
    }
    private var liveBody: some View {
        GeometryReader { geo in
            let plan = fittedPlan(geo.size)
            let _ = onExportLayout?(self, geo.size)
            ScrollViewReader { proxy in
            ScrollView([.horizontal, .vertical]) {
                Canvas { context, _ in draw(context: &context, plan: plan); drawOverlays(context: &context, plan: plan); drawDirect(context: &context, geometry: endpointGeometry(plan)) }
                    .frame(width: plan.size.width, height: plan.size.height)
                    .onContinuousHover { phase in
                        guard let orfTrack else { return }
                        if case .active(let point) = phase { orfTrack.hover(orfAt(point, plan: plan)) } else { orfTrack.hover(nil) }
                    }
                    .overlay {
                        ViewportIndicator(viewport: viewport) { context, visible in
                            drawViewport(context: &context, plan: plan, visible: visible)
                        }.allowsHitTesting(false)
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover { directHover($0, geometry: endpointGeometry(plan)) }
                    .background(SequenceCopyResponder(focusRequest: focusRequest + localFocus, copy: { onCopy?($0) }, searchCommand: onSearchCommand,
                                                      canvasAction: onAction, selectedFeatureID: selectedFeatureID))
                    .overlay(alignment: .topLeading) {
                        // Center on the selection (or its start when it wraps or spans the whole map).
                        let base: Int = {
                            guard let first = selection?.ranges.first else { return 0 }
                            if let region = selection?.region, region.ranges.count == 1 { return region.start + region.count / 2 }
                            return first.lowerBound
                        }()
                        let focus = mode == .linear ? CGPoint(x: plan.x0 + CGFloat(base)/CGFloat(max(1,layout.length))*(plan.x1-plan.x0), y: plan.axisY) : point(Double(base)/Double(max(1,layout.length))*2 * .pi,radius:plan.radius,center:plan.center)
                        // The id belongs on the 1×1 marker: .position fills its parent, so an id after
                        // it would make the scroll target the entire canvas.
                        Color.clear.frame(width: 1,height: 1).id("sequence-focus").position(focus).allowsHitTesting(false)
                    }
                    .overlay {
                        ZStack {
                            ForEach(Array(plan.shapes.enumerated()), id: \.offset) { _, shape in
                                shape.path.fill(.clear).contentShape(shape.path)
                                    .help(shape.segment.label + " · \(shape.segment.range.lowerBound + 1)–\(shape.segment.range.upperBound)")

                            }
                            ForEach(Array(plan.markers.enumerated()), id: \.offset) { _, marker in
                                Color.clear.frame(width: 12, height: 12).contentShape(Rectangle()).help(marker.label).position(marker.point)
                            }
                            ForEach(Array(plan.labels.enumerated()), id: \.offset) { _, label in
                                Color.clear.frame(width: label.rect.width, height: label.rect.height).contentShape(Rectangle())
                                    .help(label.featureID != nil ? label.text : label.sites.map { "\($0.enzyme.name) · cut \($0.cutLabel(length: layout.length, topology: record.topology))" + (uniqueEnzymes.contains($0.enzyme.name) ? " · unique" : "") }.joined(separator: "\n"))

                                    .position(x: label.rect.midX, y: label.rect.midY)
                            }
                        }
                    }
                    .overlay { ContextMenuLayer { point, window in contextMenu(at: point, plan: plan, window: window) } }
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { value in drag(value, plan: plan) }
                        .onEnded { value in
                            if !directDragEnded() && !dragged { hit(value.location, plan: plan) }
                            dragStart = nil; lastAngle = nil; sweptAngle = 0; dragged = false
                            localFocus += 1
                        })
            }.background(Color(nsColor: .textBackgroundColor))
                .onAppear { localFocus += 1; if selection != nil { proxy.scrollTo("sequence-focus",anchor:.center) } }
                // Scroll after the new geometry is laid out (zoom changes the content size).
                .onChange(of: navigationToken) { _, _ in DispatchQueue.main.async { proxy.scrollTo("sequence-focus",anchor:.center) } }
                // A zoom resizes the content; AppKit keeps the old relative center until the
                // resized document is laid out, so scroll once the new width has settled.
                .onChange(of: plan.size.width) { _, _ in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { proxy.scrollTo("sequence-focus", anchor: .center) }
                }
            }
        }
    }
    private func fittedPlan(_ viewport: CGSize) -> Plan {
        _ = layout
        let ids = sites.map(\.id)
        let key = "\(options)|\(zoom)|\(gcPrefix?.count ?? -1)|\(composition?.ready ?? false)|\(composition?.homopolymers.count ?? -1)|\(composition?.repeats.count ?? -1)" + (orfTrack == nil ? "" : "|orfs")
        if geometry.viewport == viewport, geometry.mode == mode, geometry.siteIDs == ids, geometry.unique == uniqueEnzymes, geometry.planKey == key, let plan = geometry.plan { return plan }
        let minimumRadius = max(80, 65 + CGFloat(layout.laneCount) * 10)
        let width = mode == .plasmid ? max(viewport.width, 2 * (minimumRadius + 110)) : viewport.width * CGFloat(max(1, zoom))
        let bands: CGFloat = (options.showGC ? 56 : 0) + (options.showRepeats ? 52 : 0) + (orfTrack == nil ? 0 : ORFMapTrack.linearReserve)
        let proposed = CGSize(width: width, height: max(viewport.height, mode == .linear ? 290 + CGFloat(layout.laneCount) * 44 + bands : 2 * minimumRadius + 72))
        let preliminary = makePlan(proposed)
        let bottom = [preliminary.shapes.map { $0.path.boundingRect.maxY }.max() ?? preliminary.axisY, preliminary.gcBand?.maxY ?? 0, preliminary.repeatBand?.maxY ?? 0, preliminary.orfBand?.maxY ?? 0].max()!
        let height = mode == .linear ? max(proposed.height, bottom + 42) : proposed.height
        let plan = makePlan(CGSize(width: width, height: height))
        geometry.viewport = viewport; geometry.mode = mode; geometry.siteIDs = ids; geometry.unique = uniqueEnzymes; geometry.planKey = key; geometry.plan = plan; geometry.coverageCount = -1
        return plan
    }
    #if DEBUG
    func acceptancePoints(in viewport: CGSize) -> [String: CGPoint] {
        let plan = fittedPlan(viewport)
        var points = [String: CGPoint]()
        for shape in plan.shapes { points[shape.segment.featureID] = shape.center }
        for base in [0, 49, 99, 249, layout.length - 50] where base >= 0 && base < layout.length {
            points["base-\(base)"] = mode == .linear
                ? CGPoint(x: plan.x0 + (CGFloat(base)+0.5)/CGFloat(layout.length)*(plan.x1-plan.x0), y: plan.axisY)
                : point((Double(base)+0.5)/Double(layout.length)*2 * .pi,radius:plan.radius,center:plan.center)
        }
        return points
    }
    func validatePresentation(in viewport: CGSize) throws {
        let plan = fittedPlan(viewport)
        for shape in plan.shapes {
            let bounds = shape.path.boundingRect
            guard bounds.minX >= -1, bounds.minY >= -1, bounds.maxX <= plan.size.width + 1,
                  bounds.maxY <= plan.size.height + 1, mode != .plasmid || shape.radius > 0 else {
                throw SeqDeckError.message("Feature geometry escaped its canvas or inverted a circular coordinate.")
            }
        }
        if mode == .linear && plan.axisY >= plan.size.height { throw SeqDeckError.message("Restriction labels pushed the axis outside its canvas.") }
    }
    #endif
    private func point(_ angle: Double, radius: CGFloat, center: CGPoint) -> CGPoint {
        CGPoint(x: center.x + CGFloat(sin(angle)) * radius, y: center.y - CGFloat(cos(angle)) * radius)
    }
    private func line(_ a: CGPoint, _ b: CGPoint) -> Path {
        var p = Path(); p.move(to: a); p.addLine(to: b); return p
    }
    private func arc(_ a: Double, _ b: Double, radius: CGFloat, center: CGPoint) -> Path {
        var p = Path()
        for i in 0...max(2, Int(abs(b-a) * radius / 3)) {
            let steps = max(2, Int(abs(b-a) * radius / 3))
            let q = point(a + (b-a) * Double(i)/Double(steps), radius: radius, center: center)
            if i == 0 { p.move(to: q) } else { p.addLine(to: q) }
        }
        return p
    }
    /// Circular feature body: arrowhead only on a directional, complete 3′ end; zigzag
    /// radial edges mark partial (`<`/`>`) boundaries.
    private func featureArc(_ a: Double, _ b: Double, radius: CGFloat, thickness: CGFloat, ends: VisualizationStyle.Ends, center: CGPoint) -> Path {
        let head = min((b-a)*0.48, 12/Double(max(radius,1)))
        let start = ends.headLower ? a + head : a, end = ends.headUpper ? b - head : b
        let outer = radius + thickness/2, inner = radius - thickness/2
        let depth = min(4/Double(max(radius,1)), (b-a)*0.2), teeth = 6
        var p = arc(start, end, radius: outer, center: center)
        if ends.headUpper { p.addLine(to: point(b, radius: radius, center: center)); p.addLine(to: point(end, radius: inner, center: center)) }
        else if ends.jaggedUpper {
            for i in 1...teeth { p.addLine(to: point(end - (i % 2 == 1 ? depth : 0), radius: outer - CGFloat(i) * thickness / CGFloat(teeth), center: center)) }
        } else { p.addLine(to: point(end, radius: inner, center: center)) }
        let steps = max(2, Int((end-start)*Double(radius)/3))
        for i in 0...steps { p.addLine(to: point(end - (end-start)*Double(i)/Double(steps), radius: inner, center: center)) }
        if ends.headLower { p.addLine(to: point(a, radius: radius, center: center)) }
        else if ends.jaggedLower {
            for i in 1..<teeth { p.addLine(to: point(start + (i % 2 == 1 ? depth : 0), radius: inner + CGFloat(i) * thickness / CGFloat(teeth), center: center)) }
        }
        p.closeSubpath(); return p
    }
    private func glyphEnds(_ segment: MapSegment, directional: Bool) -> VisualizationStyle.Ends {
        VisualizationStyle.ends(strand: segment.strand, directional: directional, startsHere: true, endsHere: true,
                                partialLower: segment.partialLower, partialUpper: segment.partialUpper, finalPiece: segment.piece == segment.pieceCount - 1)
    }
    private func makePlan(_ size: CGSize) -> Plan {
        let n = CGFloat(max(1, layout.length)), center = CGPoint(x: size.width/2, y: size.height/2)
        let x0: CGFloat = 34, x1 = max(100, size.width - 34)
        let features = geometry.visible
        let byID = Dictionary(features.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let directional = byID.mapValues(VisualizationStyle.isDirectional)
        let circular = record.topology == .circular
        let labelSize = options.labelSize.points
        if mode == .linear {
            let scale = (x1-x0)/n
            var ends = [CGFloat](), pending = [(RestrictionSite, CGFloat, CGFloat, Int)]()
            for site in sites.sorted(by: { ($0.topCut, $0.enzyme.name) < ($1.topCut, $1.enzyme.name) }) {
                let text = VisualizationStyle.siteLabel(site, length: layout.length, topology: record.topology)
                let width = VisualizationStyle.textWidth(text, size: labelSize + 1, weight: uniqueEnzymes.contains(site.enzyme.name) ? .bold : .regular) + 10
                let x = max(x0, min(x1-width, x0+CGFloat(site.topCut)*scale-width/2))
                let lane = ends.firstIndex { $0 + 8 <= x } ?? ends.count
                if lane == ends.count { ends.append(0) }; ends[lane] = x+width
                pending.append((site,x,width,lane))
            }
            let featureSpace = CGFloat(layout.laneCount)*44 + 70
            let labelSpace = CGFloat(ends.count)*22 + 28
            let total = featureSpace + labelSpace
            let axisY = max(80 + labelSpace, (size.height-total)/2 + labelSpace + 28)
            let labels = pending.map { site,x,width,lane in
                Label(text: VisualizationStyle.siteLabel(site, length: layout.length, topology: record.topology), rect: CGRect(x: x, y: axisY - 22 - CGFloat(lane+1)*22, width: width, height: 18), anchor: CGPoint(x:x0+CGFloat(site.topCut)*scale,y:axisY),featureID:nil,sites:[site])
            }
            let shapes = layout.segments.map { segment -> Shape in
                let rect = CGRect(x:x0+CGFloat(segment.range.lowerBound)*scale,y:axisY+42+CGFloat(segment.lane)*44,width:max(3,CGFloat(segment.range.count)*scale),height:28)
                return Shape(segment:segment,path:VisualizationStyle.glyph(rect,ends:glyphEnds(segment,directional:directional[segment.featureID] ?? true)),center:CGPoint(x:rect.midX,y:rect.midY),labelWidth:rect.width-20,angle:nil,radius:0)
            }
            // Connect consecutive joined pieces with an intron-style peak between their lanes.
            let piecesByID = Dictionary(grouping: shapes, by: { $0.segment.featureID })
            var connectors = [Connector]()
            for feature in features {
                let pieces = piecesByID[feature.id] ?? []
                guard pieces.count > 1 else { continue }
                for gap in VisualizationStyle.joinGaps(feature, length: layout.length, circular: circular) {
                    guard let left = pieces.first(where: { $0.segment.range.upperBound == gap.from }),
                          let right = pieces.first(where: { $0.segment.range.lowerBound == gap.to }) else { continue }
                    let a = CGPoint(x: x0 + CGFloat(gap.from) * scale, y: left.center.y), b = CGPoint(x: x0 + CGFloat(gap.to) * scale, y: right.center.y)
                    var path = Path()
                    if gap.from < gap.to {
                        path.move(to: a); path.addLine(to: CGPoint(x: (a.x + b.x) / 2, y: min(a.y, b.y) - 12)); path.addLine(to: b)
                    } else {
                        path.move(to: a); path.addLine(to: CGPoint(x: x1, y: a.y - 12)); path.move(to: CGPoint(x: x0, y: b.y - 12)); path.addLine(to: b)
                    }
                    connectors.append(Connector(path: path, ordered: feature.location.containsOrder))
                }
            }
            var markers = [Marker]()
            for feature in features {
                for site in feature.location.betweenSites {
                    let bond = site.left == layout.length - 1 && site.right == 0 ? layout.length : site.right
                    markers.append(Marker(featureID: feature.id, label: "\(feature.displayLabel) · between \(site.left + 1) and \(site.right + 1)", point: CGPoint(x: x0 + CGFloat(bond) * scale, y: axisY - 5), angle: nil))
                }
            }
            var plan = Plan(size:size,center:center,radius:0,axisY:axisY,titleY:max(28,axisY-labelSpace-52),x0:x0,x1:x1,shapes:shapes,labels:labels)
            plan.connectors = connectors; plan.markers = markers
            // Composition tracks sit below the deepest feature lane.
            var top = axisY + 42 + CGFloat(layout.laneCount) * 44 + 10
            if options.showGC, let gcPrefix, gcPrefix.count == layout.length + 1 {
                let band = CGRect(x: x0, y: top + 12, width: x1 - x0, height: 34)
                let samples = max(2, Int(band.width / 2))
                let window = options.gcWindow > 0 ? options.gcWindow : max(20, layout.length / 150)
                var path = Path()
                for i in 0..<samples {
                    let center = Int((Double(i) + 0.5) / Double(samples) * Double(layout.length))
                    var lower = center - window / 2, upper = lower + window
                    let value: Double
                    if circular {
                        let total = gcPrefix[layout.length]
                        func gc(_ a: Int, _ b: Int) -> Int { // a..<b with wrap
                            if a >= 0 && b <= layout.length { return gcPrefix[b] - gcPrefix[a] }
                            if a < 0 { return gcPrefix[b] + total - gcPrefix[layout.length + a] }
                            return total - gcPrefix[a] + gcPrefix[b - layout.length]
                        }
                        let w = min(window, layout.length); lower = center - w / 2; upper = lower + w
                        value = Double(gc(lower, upper)) / Double(max(1, w))
                    } else {
                        lower = max(0, lower); upper = min(layout.length, upper)
                        value = upper > lower ? Double(gcPrefix[upper] - gcPrefix[lower]) / Double(upper - lower) : 0
                    }
                    let point = CGPoint(x: band.minX + (CGFloat(i) + 0.5) / CGFloat(samples) * band.width, y: band.maxY - CGFloat(value) * band.height)
                    if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                plan.gcBand = band; plan.gcPath = path
                top = band.maxY + 10
            }
            if options.showRepeats { plan.repeatBand = CGRect(x: x0, y: top + 14, width: x1 - x0, height: 26) }
            if let orfTrack { plan.orfBand = orfTrack.linearBand(below: plan.repeatBand.map { $0.maxY + 12 } ?? top, x0: x0, x1: x1) }
            return plan
        }
        let margin = min(170, max(110, size.width*0.18))
        let radius = max(80,min((size.width-2*margin)/2,(size.height-72)/2))
        let step = min(29,max(9,(radius-65)/CGFloat(max(1,layout.laneCount+1))))
        let thickness = min(21,step*0.76)
        var labels = [Label](), shapes = [Shape]()
        // Long features carry tangent labels on the arc; short features use leaders.
        var external = Set<String>()
        for segment in layout.segments {
            let r = radius-22-CGFloat(segment.lane)*step
            let a = Double(segment.range.lowerBound)/Double(n)*2 * .pi
            let b = Double(segment.range.upperBound)/Double(n)*2 * .pi
            let available = CGFloat(b-a)*r-20
            // Inline arc text needs a ring at least as tall as the label font.
            let labelHidden = options.hiddenLabelTypes.contains(segment.type)
            let inline = !labelHidden && options.placement == .automatic && step >= labelSize + 2 && available >= VisualizationStyle.textWidth(segment.label, size: labelSize)
            shapes.append(Shape(segment:segment,path:featureArc(a,b,radius:r,thickness:thickness,ends:glyphEnds(segment,directional:directional[segment.featureID] ?? true),center:center),center:point((a+b)/2,radius:r,center:center),labelWidth:inline ? available : 0,angle:(a+b)/2,radius:r))
            if !inline && !labelHidden && external.insert(segment.featureID).inserted {
                labels.append(Label(text:segment.label,rect:.zero,anchor:point((a+b)/2,radius:r,center:center),featureID:segment.featureID,sites:[]))
            }
        }
        // Closely spaced cut sites share a leader; every site still has its tick.
        let sorted = sites.sorted { ($0.topCut,$0.enzyme.name) < ($1.topCut,$1.enzyme.name) }
        var groups = [[RestrictionSite]]()
        let separation = max(14, CGFloat(sites.count)*0.45)
        for site in sorted {
            if let last = groups.last?.last, CGFloat(site.topCut-last.topCut)/n*2 * .pi*radius < separation {
                groups[groups.count-1].append(site)
            } else { groups.append([site]) }
        }
        for group in groups {
            let cut = group.map(\.topCut).reduce(0,+)/max(1,group.count)
            let names = Array(Set(group.map { $0.enzyme.name })).sorted()
            let position = group[0].cutPosition(length: layout.length, topology: record.topology)
            let text = group.count == 1 ? VisualizationStyle.siteLabel(group[0], length: layout.length, topology: record.topology)
                : names.prefix(3).joined(separator:", ") + (names.count > 3 ? " +\(names.count-3)" : "") + " (\(position))"
            labels.append(Label(text:text,rect:.zero,anchor:point(Double(cut)/Double(n)*2 * .pi,radius:radius+5,center:center),featureID:nil,sites:group))
        }
        var packed = [Label]()
        for right in [false,true] {
            let side = labels.filter { ($0.anchor.x >= center.x) == right }.sorted { $0.anchor.y < $1.anchor.y }
            let spacing = min(labelSize + 7,(size.height-32)/CGFloat(max(1,side.count)))
            var ys = [CGFloat](), cursor: CGFloat = 16
            for label in side { let y = max(cursor,min(size.height-32,label.anchor.y-7)); ys.append(y); cursor=y+spacing }
            if let last=ys.last, last > size.height-32 {
                ys[ys.count-1]=size.height-32
                if ys.count>1 { for i in stride(from:ys.count-2,through:0,by:-1) { ys[i]=min(ys[i],ys[i+1]-spacing) } }
            }
            for (label,y) in zip(side,ys) {
                let width = max(60,margin-22)
                let x = right ? center.x+radius+14 : center.x-radius-14-width
                packed.append(Label(text:label.text,rect:CGRect(x:x,y:y,width:width,height:16),anchor:label.anchor,featureID:label.featureID,sites:label.sites))
            }
        }
        let piecesByID = Dictionary(grouping: shapes, by: { $0.segment.featureID })
        var connectors = [Connector]()
        for feature in features {
            let pieces = piecesByID[feature.id] ?? []
            guard pieces.count > 1 else { continue }
            for gap in VisualizationStyle.joinGaps(feature, length: layout.length, circular: true) {
                guard let left = pieces.first(where: { $0.segment.range.upperBound == gap.from || ($0.segment.range.upperBound == layout.length && gap.from == 0) }),
                      let right = pieces.first(where: { $0.segment.range.lowerBound == gap.to }) else { continue }
                let a = Double(gap.from)/Double(n)*2 * .pi
                var b = Double(gap.to)/Double(n)*2 * .pi
                if b <= a { b += 2 * .pi }
                var path = arc(a, b, radius: left.radius, center: center)
                path.addLine(to: point(b, radius: right.radius, center: center))
                connectors.append(Connector(path: path, ordered: feature.location.containsOrder))
            }
        }
        var markers = [Marker]()
        for feature in features {
            for site in feature.location.betweenSites {
                let bond = site.left == layout.length - 1 && site.right == 0 ? 0 : site.right
                let angle = Double(bond)/Double(n)*2 * .pi
                markers.append(Marker(featureID: feature.id, label: "\(feature.displayLabel) · between \(site.left + 1) and \(site.right + 1)", point: point(angle, radius: radius + 6, center: center), angle: angle))
            }
        }
        var plan = Plan(size:size,center:center,radius:radius,axisY:0,titleY:0,x0:x0,x1:x1,shapes:shapes,labels:packed)
        plan.connectors = connectors; plan.markers = markers
        plan.innerRadius = radius - 22 - CGFloat(max(0, layout.laneCount - 1)) * step - thickness / 2
        if orfTrack != nil, let ring = ORFMapTrack.ring(inside: plan.innerRadius) { plan.orfRing = ring; plan.innerRadius = ring.inner - 4 }
        return plan
    }
    private func overviewCoverage(_ plan: Plan) -> [Range<Int>] {
        if geometry.coverageGeneration == motifGeneration && geometry.coverageCount == motifCoverage.count { return geometry.coverage }
        let pixels = mode == .linear ? plan.x1 - plan.x0 : 2 * .pi * plan.radius
        let gap = Int(Double(layout.length) / max(1,pixels))
        var result = [Range<Int>]()
        for range in motifCoverage {
            if let last = result.last, range.lowerBound - last.upperBound <= gap { result[result.count-1] = last.lowerBound..<range.upperBound }
            else { result.append(range) }
        }
        geometry.coverage = result; geometry.coverageCount = motifCoverage.count; geometry.coverageGeneration = motifGeneration
        return result
    }
    private func draw(context: inout GraphicsContext, plan: Plan) {
        let n = CGFloat(max(1,layout.length)), dark = colorScheme == .dark
        let scale = (plan.x1-plan.x0)/n
        if mode == .linear {
            // When zoomed the canvas scrolls; the window title already names the record.
            if zoom <= 1 {
                context.draw(Text(record.summary.name).font(.system(size:16,weight:.semibold)),at:CGPoint(x:plan.size.width/2,y:plan.titleY))
                context.draw(Text("\(layout.length.formatted()) bp · \(record.topology.rawValue) · \(sites.count) selected sites").font(.system(size:11)).foregroundStyle(.secondary),at:CGPoint(x:plan.size.width/2,y:plan.titleY+22))
            }
            context.stroke(line(CGPoint(x:plan.x0,y:plan.axisY),CGPoint(x:plan.x1,y:plan.axisY)),with:.color(.secondary),lineWidth:1.3)
            for base in rulerBases(step: tickStep(width:plan.x1-plan.x0)) {
                // One-based base numbers, ticked at the base's center.
                let x=plan.x0+(CGFloat(base)-0.5)*scale
                context.stroke(line(CGPoint(x:x,y:plan.axisY),CGPoint(x:x,y:plan.axisY+6)),with:.color(.secondary),lineWidth:1)
                context.draw(Text("\(base.formatted())").font(.system(size:10,design:.monospaced)).foregroundStyle(.secondary),at:CGPoint(x:x,y:plan.axisY+17))
            }
        } else {
            context.stroke(arc(0,2 * .pi,radius:plan.radius,center:plan.center),with:.color(.secondary.opacity(0.65)),lineWidth:2)
            for base in rulerBases(step: tickStep(width:2 * .pi*plan.radius)) where base == 1 || base != layout.length {
                let a=(Double(base)-0.5)/Double(n)*2 * .pi
                context.stroke(line(point(a,radius:plan.radius-3,center:plan.center),point(a,radius:plan.radius+4,center:plan.center)),with:.color(.secondary),lineWidth:1)
                context.draw(Text("\(base)").font(.system(size:9,design:.monospaced)).foregroundStyle(.secondary),at:point(a,radius:plan.radius-10,center:plan.center))
            }
            // Crowded rings reach the center; the record name is already in the window title.
            if plan.innerRadius >= 70 {
                let title=VisualizationStyle.fitted(record.summary.name,width:min(max(90,plan.radius*1.25),plan.innerRadius*1.7),size:13)
                context.draw(Text(title).font(.system(size:13,weight:.semibold)),at:CGPoint(x:plan.center.x,y:plan.center.y-12))
                context.draw(Text("\(layout.length.formatted()) bp · circular").font(.system(size:11,design:.monospaced)).foregroundStyle(.secondary),at:CGPoint(x:plan.center.x,y:plan.center.y+9))
                context.draw(Text("\(sites.count) selected sites").font(.system(size:10)).foregroundStyle(.secondary),at:CGPoint(x:plan.center.x,y:plan.center.y+29))
            }
        }
        for range in overviewCoverage(plan) {
            if mode == .linear {
                context.fill(Path(CGRect(x: plan.x0 + CGFloat(range.lowerBound) * scale, y: plan.axisY - 9, width: max(2, CGFloat(range.count) * scale), height: 18)), with: .color(.yellow.opacity(0.4)))
            } else {
                let a = Double(range.lowerBound)/Double(n)*2 * .pi, b = Double(range.upperBound)/Double(n)*2 * .pi
                context.stroke(arc(a, max(b,a + 2 / plan.radius), radius: plan.radius, center: plan.center), with: .color(.yellow.opacity(0.65)), lineWidth: 10)
            }
        }
        var highlighted = selection?.ranges ?? []
        if let selectedBases { highlighted.append(selectedBases) }
        if let f=selectedFragment { highlighted += f.wrapsOrigin ? [f.start..<layout.length,0..<f.end] : [f.start..<f.end] }
        for range in highlighted where !range.isEmpty {
            if mode == .linear {
                context.fill(Path(CGRect(x:plan.x0+CGFloat(range.lowerBound)*scale,y:plan.axisY-7,width:max(3,CGFloat(range.count)*scale),height:14)),with:.color(.accentColor.opacity(0.3)))
            } else {
                context.stroke(arc(Double(range.lowerBound)/Double(n)*2 * .pi,max(Double(range.upperBound)/Double(n)*2 * .pi,Double(range.lowerBound)/Double(n)*2 * .pi+3/plan.radius),radius:plan.radius,center:plan.center),with:.color(.accentColor.opacity(0.8)),lineWidth:8)
            }
        }
        for connector in plan.connectors {
            context.stroke(connector.path, with: .color(.secondary), style: StrokeStyle(lineWidth: 1, dash: connector.ordered ? [3, 3] : []))
        }
        for shape in plan.shapes {
            let feature=geometry.byID[shape.segment.featureID]
            let color=VisualizationStyle.color(feature,type:shape.segment.type,dark:dark,strand:shape.segment.strand)
            context.fill(shape.path,with:.color(Color(nsColor:color)))
            let selected = shape.segment.featureID == selectedFeatureID || (selection?.ranges.contains { $0.lowerBound <= shape.segment.range.lowerBound && $0.upperBound >= shape.segment.range.upperBound } ?? false)
            context.stroke(shape.path,with:.color(selected ? .accentColor : Color(nsColor:color.blended(withFraction:0.35,of:.black)!)),lineWidth:selected ? 2 : 0.8)
            let ink = Color(nsColor: VisualizationStyle.labelColor(on: color))
            if let angle=shape.angle, shape.labelWidth>0 {
                arcText(shape.segment.label,angle:angle,radius:shape.radius,center:plan.center,color:ink,size:options.labelSize.points,context:&context)
            } else if shape.angle == nil && shape.labelWidth>16 && !options.hiddenLabelTypes.contains(shape.segment.type) {
                context.draw(Text(VisualizationStyle.fitted(shape.segment.label,width:shape.labelWidth,size:options.labelSize.points)).font(.system(size:options.labelSize.points,weight:.medium)).foregroundStyle(ink),at:shape.center)
            }
        }
        for marker in plan.markers {
            var triangle = Path()
            let tip = marker.point, size: CGFloat = 5
            if let angle = marker.angle {
                triangle.move(to: point(angle, radius: plan.radius + 1, center: plan.center))
                triangle.addLine(to: point(angle - Double(size) / Double(plan.radius), radius: plan.radius + 9, center: plan.center))
                triangle.addLine(to: point(angle + Double(size) / Double(plan.radius), radius: plan.radius + 9, center: plan.center))
            } else {
                triangle.move(to: CGPoint(x: tip.x, y: tip.y + 4)); triangle.addLine(to: CGPoint(x: tip.x - size, y: tip.y - 5)); triangle.addLine(to: CGPoint(x: tip.x + size, y: tip.y - 5))
            }
            triangle.closeSubpath()
            context.fill(triangle, with: .color(marker.featureID == selectedFeatureID ? .accentColor : .pink))
        }
        for site in sites {
            let focused=site.id==selectedSite?.id
            let p: Path
            if mode == .linear {
                let x=plan.x0+CGFloat(site.topCut)*scale
                p=line(CGPoint(x:x,y:plan.axisY-9),CGPoint(x:x,y:plan.axisY+3))
            } else {
                let a=Double(site.topCut)/Double(n)*2 * .pi
                p=line(point(a,radius:plan.radius-2,center:plan.center),point(a,radius:plan.radius+7,center:plan.center))
            }
            context.stroke(p,with:.color(focused ? .orange : .secondary.opacity(0.6)),lineWidth:focused ? 2.5 : 0.7)
        }
        // The selected feature's label draws last so it is never covered.
        for label in plan.labels.sorted(by: { ($0.featureID == selectedFeatureID ? 1 : 0) < ($1.featureID == selectedFeatureID ? 1 : 0) }) {
            let right=label.rect.midX>plan.center.x
            let endpoint=mode == .linear ? CGPoint(x:label.rect.midX,y:label.rect.maxY) : CGPoint(x:right ? label.rect.minX-3 : label.rect.maxX+3,y:label.rect.midY)
            var leader=Path(); leader.move(to:label.anchor)
            if mode == .plasmid {
                let angle = atan2(label.anchor.x-plan.center.x, plan.center.y-label.anchor.y)
                leader.addLine(to:point(angle,radius:plan.radius+10,center:plan.center))
                leader.addLine(to:CGPoint(x:right ? plan.center.x+plan.radius+12 : plan.center.x-plan.radius-12,y:label.rect.midY))
            }
            leader.addLine(to:endpoint)
            context.stroke(leader,with:.color(.secondary.opacity(0.42)),lineWidth:0.7)
            let focused=label.featureID==selectedFeatureID && label.featureID != nil || label.sites.contains { $0.id==selectedSite?.id }
            let fontSize: CGFloat = options.labelSize.points + (mode == .linear ? 1 : 0)
            let text=VisualizationStyle.fitted(label.text,width:label.rect.width,size:fontSize)
            let unique = label.featureID == nil && !label.sites.isEmpty && label.sites.allSatisfy { uniqueEnzymes.contains($0.enzyme.name) }
            context.draw(Text(text).font(.system(size:fontSize,weight:label.featureID != nil ? (label.featureID == selectedFeatureID ? .bold : .medium) : (unique ? .bold : .regular))).foregroundStyle(focused ? Color.accentColor : (label.featureID != nil ? .primary : .secondary)),at:CGPoint(x:mode == .linear ? label.rect.midX : (right ? label.rect.minX : label.rect.maxX),y:label.rect.midY),anchor:mode == .linear ? .center : (right ? .leading : .trailing))
        }
    }
    private struct ViewportIndicator: View {
        @ObservedObject var viewport: ViewportState
        let draw: (inout GraphicsContext, Range<Int>?) -> Void
        var body: some View { Canvas { context, _ in draw(&context, viewport.visible) } }
    }
    private func drawViewport(context: inout GraphicsContext, plan: Plan, visible: Range<Int>?) {
        let n = CGFloat(max(1, layout.length)), scale = (plan.x1 - plan.x0) / n
        if let visible {
            if mode == .linear {
                let rect = CGRect(x: plan.x0 + CGFloat(visible.lowerBound) * scale, y: plan.axisY - 14, width: max(3, CGFloat(visible.count) * scale), height: 28)
                context.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(.accentColor.opacity(0.10)))
                context.stroke(Path(roundedRect: rect, cornerRadius: 3), with: .color(.accentColor.opacity(0.55)), lineWidth: 1)
            } else {
                let a = Double(visible.lowerBound) / Double(n) * 2 * .pi, b = Double(visible.upperBound) / Double(n) * 2 * .pi
                context.stroke(arc(a, max(b, a + 3 / plan.radius), radius: plan.radius + 12, center: plan.center), with: .color(.accentColor.opacity(0.5)), lineWidth: 4)
            }
        }
    }
    /// GC plot, homopolymers and repeats (Linear Map), the split view's visible-row
    /// indicator, and a selection readout. All are display-only.
    private func drawOverlays(context: inout GraphicsContext, plan: Plan) {
        let n = CGFloat(max(1, layout.length)), scale = (plan.x1 - plan.x0) / n
        orfTrack?.draw(&context, band: plan.orfBand, ring: plan.orfRing, center: plan.center, dark: colorScheme == .dark)
        if let band = plan.gcBand, let path = plan.gcPath {
            context.fill(Path(band), with: .color(.secondary.opacity(0.06)))
            context.stroke(line(CGPoint(x: band.minX, y: band.midY), CGPoint(x: band.maxX, y: band.midY)), with: .color(.secondary.opacity(0.35)), style: StrokeStyle(lineWidth: 0.6, dash: [3, 3]))
            context.stroke(path, with: .color(.purple.opacity(0.85)), lineWidth: 1.2)
            let window = options.gcWindow > 0 ? options.gcWindow : max(20, layout.length / 150)
            context.draw(Text("GC · \(window) bp window").font(.system(size: 9)).foregroundStyle(.secondary), at: CGPoint(x: band.minX, y: band.minY - 7), anchor: .leading)
            context.draw(Text("50%").font(.system(size: 8, design: .monospaced)).foregroundStyle(.tertiary), at: CGPoint(x: band.minX - 3, y: band.midY), anchor: .trailing)
        }
        if let band = plan.repeatBand {
            let found = (composition?.repeats.count ?? 0) + (composition?.homopolymers.count ?? 0)
            context.draw(Text(composition?.ready == true ? (found == 0 ? "Repeats (≥16 bp) and homopolymers (≥8): none found" : "Repeats (≥16 bp) and homopolymers (≥8)") : "Finding repeats…").font(.system(size: 9)).foregroundStyle(.secondary), at: CGPoint(x: band.minX, y: band.minY - 7), anchor: .leading)
            context.stroke(line(CGPoint(x: band.minX, y: band.maxY), CGPoint(x: band.maxX, y: band.maxY)), with: .color(.secondary.opacity(0.3)), lineWidth: 0.6)
            if let composition, composition.ready {
                for pair in composition.repeats.prefix(80) {
                    let color: Color = pair.inverted ? .purple : .teal
                    for start in [pair.first, pair.second] {
                        context.fill(Path(CGRect(x: plan.x0 + CGFloat(start) * scale, y: band.maxY - 8, width: max(2, CGFloat(pair.length) * scale), height: 7)), with: .color(color.opacity(0.75)))
                    }
                    let a = plan.x0 + (CGFloat(pair.first) + CGFloat(pair.length) / 2) * scale, b = plan.x0 + (CGFloat(pair.second) + CGFloat(pair.length) / 2) * scale
                    var arcPath = Path(); arcPath.move(to: CGPoint(x: a, y: band.maxY - 9))
                    arcPath.addQuadCurve(to: CGPoint(x: b, y: band.maxY - 9), control: CGPoint(x: (a + b) / 2, y: band.minY - 2))
                    context.stroke(arcPath, with: .color(color.opacity(0.35)), lineWidth: 0.8)
                }
                for run in composition.homopolymers {
                    for piece in run.ranges {
                        context.fill(Path(CGRect(x: plan.x0 + CGFloat(piece.lowerBound) * scale, y: band.maxY + 2, width: max(2, CGFloat(piece.count) * scale), height: 5)), with: .color(.red.opacity(0.8)))
                    }
                }
            }
        }
        if let selection, let first = selection.ranges.first, let last = selection.ranges.last, selection.count > 1 {
            let text = "\((first.lowerBound + 1).formatted())–\(last.upperBound.formatted()) · \(selection.count.formatted()) bp"
            let width = VisualizationStyle.textWidth(text, size: 10) + 14
            var at: CGPoint
            if mode == .linear {
                let mid = (CGFloat(first.lowerBound) + CGFloat(selection.region?.count ?? (last.upperBound - first.lowerBound)) / 2) * scale + plan.x0
                at = CGPoint(x: min(max(mid, plan.x0 + width / 2), plan.x1 - width / 2), y: plan.axisY + 31)
            } else { at = CGPoint(x: plan.center.x, y: plan.center.y + (plan.innerRadius >= 70 ? 50 : 0)) }
            let badge = CGRect(x: at.x - width / 2, y: at.y - 9, width: width, height: 18)
            context.fill(Path(roundedRect: badge, cornerRadius: 9), with: .color(.accentColor.opacity(0.16)))
            context.draw(Text(text).font(.system(size: 10, design: .monospaced)).foregroundStyle(Color.accentColor), at: at)
        }
    }
    /// Base 1 plus each multiple of the step, without duplicates.
    private func rulerBases(step: Int) -> [Int] {
        guard layout.length > 0 else { return [] }
        return [1] + Array(stride(from: step, through: layout.length, by: step)).filter { $0 > 1 }
    }
    private func tickStep(width: CGFloat) -> Int {
        let raw=Double(layout.length)/Double(max(2,Int(width/100)))
        let magnitude=pow(10,floor(log10(max(1,raw))))
        return max(1,Int(([1.0,2,5,10].first { $0*magnitude>=raw } ?? 10)*magnitude))
    }
    private func arcText(_ text: String, angle: Double, radius: CGFloat, center: CGPoint, color: Color, size: CGFloat, context: inout GraphicsContext) {
        let widths=text.map { VisualizationStyle.textWidth(String($0),size:size) }
        let total=widths.reduce(0,+), reverse=angle > .pi/2 && angle < 3 * .pi/2
        var offset = -total/2
        for (char,width) in zip(text,widths) {
            let a=angle+(reverse ? -1 : 1)*Double(offset+width/2)/radius
            let p=point(a,radius:radius,center:center)
            var c=context; c.translateBy(x:p.x,y:p.y); c.rotate(by:.radians(a+(reverse ? .pi : 0)))
            c.draw(Text(String(char)).font(.system(size:size,weight:.medium)).foregroundStyle(color),at:.zero)
            offset += width
        }
    }
    /// The object a right-click targets, using the same geometry as clicks.
    private func contextTarget(at point: CGPoint, plan: Plan) -> (feature: String?, site: RestrictionSite?) {
        if let label = plan.labels.first(where: { $0.rect.contains(point) }) { return (label.featureID, label.featureID == nil ? label.sites.first : nil) }
        if let shape = plan.shapes.reversed().first(where: { $0.path.contains(point) }) { return (shape.segment.featureID, nil) }
        if let marker = plan.markers.first(where: { hypot($0.point.x - point.x, $0.point.y - point.y) < 8 }) { return (marker.featureID, nil) }
        return (nil, nil)
    }
    private func contextMenu(at point: CGPoint, plan: Plan, window: NSWindow?) -> NSMenu? {
        guard let onAction else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let canEditAnnotations = record.summary.deletedAt == nil
        let canEditRecord = canEditAnnotations && !ScratchTab.isScratchID(record.id)
        defer { ImageExportMenu.addItems(to: menu, view: .map) { onAction(.image($0)) } }
        func add(_ title: String, enabled: Bool = true, _ action: @escaping () -> Void) {
            let item = ClosureMenuItem(title: title, handler: action); item.isEnabled = enabled; menu.addItem(item)
        }
        let target = contextTarget(at: point, plan: plan)
        if let id = target.feature, let feature = geometry.byID[id] {
            // Right-clicking a feature selects it, so every item targets what was clicked.
            if id != selectedFeatureID { featureHit(id) }
            let name = "“\(feature.displayLabel)”"
            add("Edit \(name)…", enabled: canEditAnnotations) { onAction(.editFeature(id)) }
            add("Delete \(name)", enabled: canEditAnnotations) { onAction(.deleteFeature(id)) }
            menu.addItem(.separator())
            add("Copy Sequence") { onAction(.copyFeature(id, reverse: false)) }
            add("Copy Reverse Complement") { onAction(.copyFeature(id, reverse: true)) }
            if feature.type == "CDS" { add("Copy Translation") { onAction(.copyTranslation(id)) } }
            SelectionExportMenu.add(to: menu, SelectionCopyAvailability(feature: feature, length: record.summary.length, circular: record.topology == .circular), perform: onAction)
            FeaturePasteMenu.add(to: menu, in: window, perform: onAction)
            menu.addItem(.separator())
            add("Hide \(name)") { onAction(.hideFeature(id)) }
            add("Hide All \(feature.type) Features") { onAction(.hideType(feature.type)) }
            return menu
        }
        if let orf = orfAt(point, plan: plan) {
            AnalysisAction.addORFItems(orf, to: menu, allowsAnnotation: canEditRecord) { onAction(.analysis($0)) }
            return menu
        }
        if let site = target.site {
            add("Select \(site.enzyme.name) Site") { onSite(site) }
            add("Show \(site.enzyme.name) in Digests") { onAction(.showSiteInDigests(site)) }
            return menu
        }
        let hasSelection = selection != nil
        add("Copy", enabled: hasSelection) { onAction(.copySelection(reverse: false)) }
        add("Copy Reverse Complement", enabled: hasSelection) { onAction(.copySelection(reverse: true)) }
        SelectionExportMenu.add(to: menu, SelectionCopyAvailability(selection: selection, feature: { geometry.byID[$0] }, length: record.summary.length, circular: record.topology == .circular), perform: onAction)
        FeaturePasteMenu.add(to: menu, in: window, perform: onAction)
        menu.addItem(.separator())
        add("Annotate Selection…", enabled: canEditAnnotations && hasSelection) { onAction(.annotateSelection) }
        add("Find Enzymes in Selection", enabled: hasSelection) { onAction(.findEnzymesInSelection) }
        add("Use Selection for Find", enabled: hasSelection) { onAction(.useSelectionForFind) }
        if mode == .linear { add("Zoom to Selection", enabled: hasSelection) { onAction(.zoomToSelection) } }
        menu.addItem(.separator()); add("Annotate from My Library…", enabled: canEditRecord) { onAction(.annotateFromLibrary) }
        return menu
    }
    private func orfAt(_ point: CGPoint, plan: Plan) -> OpenReadingFrame? {
        orfTrack?.hit(point, band: plan.orfBand, ring: plan.orfRing, center: plan.center)
    }
    private func featureHit(_ id: String) {
        if let onFeatureGesture { onFeatureGesture(id, NSApp.currentEvent?.modifierFlags.contains(.shift) == true) } else { onFeature(id) }
    }
    private func coordinate(_ p: CGPoint, plan: Plan) -> Int {
        if mode == .linear { return min(layout.length - 1, max(0, Int((p.x-plan.x0)/(plan.x1-plan.x0)*CGFloat(layout.length)))) }
        var angle = atan2(p.x-plan.center.x, plan.center.y-p.y)
        if angle < 0 { angle += 2 * .pi }
        return min(layout.length - 1, max(0, Int(angle/(2 * .pi)*Double(layout.length))))
    }
    private func drag(_ value: DragGesture.Value, plan: Plan) {
        if directDragChanged(value, geometry: endpointGeometry(plan)) { return }
        guard layout.length > 0 else { return }
        if dragStart == nil {
            // Feature/label clicks belong to annotation selection, never a base drag.
            guard !plan.shapes.contains(where: { $0.path.contains(value.startLocation) }),
                  !plan.labels.contains(where: { $0.rect.contains(value.startLocation) }) else { return }
            if mode == .plasmid {
                guard abs(hypot(value.startLocation.x-plan.center.x,value.startLocation.y-plan.center.y)-plan.radius) < 22 else { return }
            } else { guard abs(value.startLocation.y-plan.axisY) < 24 else { return } }
            dragStart = coordinate(value.startLocation, plan: plan)
            lastAngle = atan2(value.startLocation.x-plan.center.x,plan.center.y-value.startLocation.y)
        }
        guard let start = dragStart, hypot(value.translation.width,value.translation.height) >= 3 || dragged else { return }
        if !dragged { onBase?(start, NSApp.currentEvent?.modifierFlags.contains(.shift) == true); localFocus += 1 }
        dragged = true
        let end = coordinate(value.location, plan: plan)
        if mode == .linear { onBase?(end, true); return }
        let angle = atan2(value.location.x-plan.center.x,plan.center.y-value.location.y)
        var delta = angle - (lastAngle ?? angle)
        if delta > .pi { delta -= 2 * .pi }; if delta < -.pi { delta += 2 * .pi }
        sweptAngle += delta; lastAngle = angle
        let count: Int
        let origin: Int
        if abs(sweptAngle) >= 2 * .pi { count = layout.length; origin = start }
        else if sweptAngle >= 0 { origin = start; count = (end-start+layout.length)%layout.length+1 }
        else { origin = end; count = (start-end+layout.length)%layout.length+1 }
        if let region = SequenceRegion(start: origin, count: count, length: layout.length, circular: true) { onRegion?(region) }
    }
    private func hit(_ point: CGPoint, plan: Plan) {
        if let label=plan.labels.first(where: { $0.rect.contains(point) }) {
            if let id=label.featureID {
                featureHit(id)
                if (NSApp.currentEvent?.clickCount ?? 1) >= 2 { onEditFeature?(id) }
            } else if let site=label.sites.first { onSite(site) }
            return
        }
        if let shape=plan.shapes.reversed().first(where: { $0.path.contains(point) }) {
            featureHit(shape.segment.featureID)
            if (NSApp.currentEvent?.clickCount ?? 1) >= 2 { onEditFeature?(shape.segment.featureID) }
            return
        }
        if let marker=plan.markers.first(where: { hypot($0.point.x-point.x,$0.point.y-point.y) < 8 }) { featureHit(marker.featureID); return }
        if let orf = orfAt(point, plan: plan) { onAction?(.analysis(.selectORF(orf, reveal: true))); return }
        let n=CGFloat(max(1,layout.length))
        let coordinate: Int
        if mode == .linear {
            coordinate=min(layout.length-1,max(0,Int((point.x-plan.x0)/(plan.x1-plan.x0)*n)))
            if abs(point.y-plan.axisY)<20,let site=sites.min(by:{ abs($0.topCut-coordinate)<abs($1.topCut-coordinate) }),CGFloat(abs(site.topCut-coordinate))*(plan.x1-plan.x0)/n<9 { onSite(site); return }
        } else {
            let dx=point.x-plan.center.x,dy=point.y-plan.center.y
            guard abs(hypot(dx,dy)-plan.radius)<22 else { return }
            var angle=atan2(dx,-dy); if angle<0 { angle += 2 * .pi }
            coordinate=min(layout.length-1,Int(angle/(2 * .pi)*Double(n)))
            func distance(_ cut: Int) -> Int { let d=abs(cut-coordinate); return min(d,layout.length-d) }
            if let site=sites.min(by:{ distance($0.topCut)<distance($1.topCut) }),CGFloat(distance(site.topCut))/n*2 * .pi*plan.radius<9 { onSite(site); return }
        }
        if let onBase { onBase(coordinate, NSApp.currentEvent?.modifierFlags.contains(.shift) == true) }
        else { onInterval(coordinate..<min(layout.length,coordinate+1)) }
    }
}

// MARK: Direct manipulation — map geometry for SelectionHandles.swift
extension MoleculeMapView {
    private func endpointGeometry(_ plan: Plan) -> MapEndpointGeometry {
        MapEndpointGeometry(linear: mode == .linear, x0: plan.x0, x1: plan.x1, axisY: plan.axisY, center: plan.center, radius: plan.radius,
                            length: layout.length, circular: record.topology == .circular)
    }
}

// MARK: Image export (ImageExport.swift)
extension MoleculeMapView {
    /// This map's drawing at `viewport` for offscreen rendering. Without `includeSelection`
    /// the selection, selected feature, site and fragment and Find highlights are dropped.
    func exportCopy(viewport: CGSize, includeSelection: Bool) -> MoleculeMapView {
        var copy = MoleculeMapView(record: record, mode: mode,
            selectedFeatureID: includeSelection ? selectedFeatureID : nil, selectedBases: includeSelection ? selectedBases : nil,
            selection: includeSelection ? selection : nil, motifCoverage: includeSelection ? motifCoverage : [],
            motifGeneration: includeSelection ? motifGeneration : nil,
            selectedFragment: includeSelection ? selectedFragment : nil, sites: sites, selectedSite: includeSelection ? selectedSite : nil,
            uniqueEnzymes: uniqueEnzymes, hidden: hidden, options: options, zoom: zoom,
            gcPrefix: gcPrefix, composition: composition, onFeature: { _ in }, onSite: { _ in }, onInterval: { _ in })
        copy.orfTrack = orfTrack
        copy.exportViewport = viewport
        return copy
    }
    /// The drawn size for `exportViewport`; plans can be wider (zoom) or taller than the viewport.
    func exportSize() -> CGSize { fittedPlan(exportViewport ?? .zero).size }
    private func exportBody(_ viewport: CGSize) -> some View {
        let plan = fittedPlan(viewport)
        return Canvas { context, _ in draw(context: &context, plan: plan); drawOverlays(context: &context, plan: plan) }
            .frame(width: plan.size.width, height: plan.size.height)
    }
}
